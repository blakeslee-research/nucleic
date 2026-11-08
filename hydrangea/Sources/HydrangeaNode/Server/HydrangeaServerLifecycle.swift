import Foundation
import HydrangeaProtocol
import HydrangeaMesh
import HydrangeaCore
import HydrangeaTransfer
import HydrangeaMirror

public protocol HydrangeaNodeMigrationHook: Sendable {
    func nodeServerDidCommit(_ lease: HydrangeaNodeServerLease) async
    func nodeClientDidCommit(_ lease: HydrangeaNodeClientLease) async
    func nodeGenerationWillStop(_ notice: HydrangeaNodeGenerationStopNotice) async
    func nodePairedDevicesChanged(_ devices: [HydrangeaPairedDevice]) async
}

extension HydrangeaNodeMigrationHook {
    public func nodeClientDidCommit(_ lease: HydrangeaNodeClientLease) async {}
    public func nodeGenerationWillStop(_ notice: HydrangeaNodeGenerationStopNotice) async {}
}

public struct HydrangeaNodeGenerationStopNotice: Sendable {
    public let generationID: UInt64
}

public actor HydrangeaNodeServerLease {
    public nonisolated let generationID: UInt64
    public nonisolated let identity: DeviceIdentity
    public nonisolated let store: any PairedDeviceStore
    public nonisolated let host: SyncHost

    init(
        generationID: UInt64,
        identity: DeviceIdentity,
        store: any PairedDeviceStore,
        host: SyncHost
    ) {
        self.generationID = generationID
        self.identity = identity
        self.store = store
        self.host = host
    }
}

public struct HydrangeaNodeIdentityLoader: Sendable {
    public var load: @Sendable () async throws -> DeviceIdentity
    var reset: @Sendable () async -> Void
    var persistenceCoordinatorOwned: Bool

    init(
        load: @escaping @Sendable () async throws -> DeviceIdentity,
        reset: @escaping @Sendable () async -> Void = {},
        persistenceCoordinatorOwned: Bool = false
    ) {
        self.load = load
        self.reset = reset
        self.persistenceCoordinatorOwned = persistenceCoordinatorOwned
    }

    public static func live(secretStore: any VerifiedSecretStore) -> HydrangeaNodeIdentityLoader {
        HydrangeaNodeIdentityLoader(
            load: { try HostIdentityStore.load(from: secretStore) },
            reset: {
                try? HostIdentityStore.reset(in: secretStore)
                try? RelayRoomCredentialStore.clear(from: secretStore)
            },
            persistenceCoordinatorOwned: true)
    }
}

public struct HydrangeaPairedStoreFactory: Sendable {
    var makeStore: @Sendable (URL?) -> any PairedDeviceStore
    var resetStore: @Sendable (URL?, any PairedDeviceStore) async -> Void
    var persistenceCoordinatorOwned: Bool

    init(
        makeStore: @escaping @Sendable (URL?) -> any PairedDeviceStore,
        resetStore: @escaping @Sendable (URL?, any PairedDeviceStore) async -> Void,
        persistenceCoordinatorOwned: Bool = false
    ) {
        self.makeStore = makeStore
        self.resetStore = resetStore
        self.persistenceCoordinatorOwned = persistenceCoordinatorOwned
    }

    public static let live = HydrangeaPairedStoreFactory(
        makeStore: { url in
            if let url { return FilePairedDeviceStore(url: url) }
            return InMemoryPairedDeviceStore()
        },
        resetStore: { url, store in
            if let url {
                try? FileManager.default.removeItem(at: url)
            } else {
                for device in await store.all() { await store.remove(device.deviceID) }
                for tombstone in await store.tombstones() {
                    await store.removeTombstone(tombstone.deviceID)
                }
            }
        },
        persistenceCoordinatorOwned: true)
}

public struct HydrangeaHostFactory: Sendable {
    var makeHost: @Sendable (
        _ identity: DeviceIdentity,
        _ bridge: any SyncHostBridge,
        _ store: any PairedDeviceStore,
        _ pushRelay: PushRelayClient?,
        _ directPathEnabled: Bool,
        _ relayMembership: @escaping @Sendable (String) async -> WireRelayMembership?
    ) -> SyncHost
    var startHost: @Sendable (SyncHost, any SyncListener) async throws -> Void
    // The stop boundary owns the listener stored by SyncHost.start; SyncHost.stop() must stop it.
    var stopHost: @Sendable (SyncHost) async -> Void

    public static let live = HydrangeaHostFactory(
        makeHost: { identity, bridge, store, pushRelay, directPathEnabled, relayMembership in
            SyncHost(
                identity: identity,
                bridge: bridge,
                store: store,
                pushRelay: pushRelay,
                relayMembership: relayMembership,
                directPathEnabled: directPathEnabled)
        },
        startHost: { host, listener in try await host.start(listener: listener) },
        stopHost: { host in await host.stop() })
}

public struct HydrangeaNodeClock: Sendable {
    var now: @Sendable () -> Date
    var sleep: @Sendable (Duration) async throws -> Void

    public static let continuous = HydrangeaNodeClock(
        now: Date.init,
        sleep: { try await Task.sleep(for: $0) })
}

public struct HydrangeaNodeServerDependencies: Sendable {
    public var identityLoader: HydrangeaNodeIdentityLoader
    var pairedStoreFactory: HydrangeaPairedStoreFactory
    var pairedStoreURL: URL?
    var listenerFactory: HydrangeaListenerFactory
    var tailnetFactory: HydrangeaTailnetFactory
    var relayFactory: HydrangeaRelayFactory
    var hostFactory: HydrangeaHostFactory
    var clock: HydrangeaNodeClock
    var persistenceRuntime: HydrangeaPersistenceRuntime
    var hostBridge: any SyncHostBridge
    var migrationHook: any HydrangeaNodeMigrationHook
    var supplementalListeners: [any SyncListener]
    var clientDependencies: HydrangeaNodeClientDependencies = .live
    public var durabilityRuntimeFactory: HydrangeaDurabilityRuntimeFactory
    public var durabilityEscrow: HydrangeaDurabilityEscrowSeam
    public var ownerDeviceIDProvider: HydrangeaOwnerDeviceIDProvider
    var transferPersistence: any HydrangeaTransferPersistence
    var transferRepository: any HydrangeaTransferRepository
    var transferMirrorSource: any HydrangeaTransferMirrorSource
    var transferClaimProjection: any HydrangeaTransferClaimProjection
    var transferTransport: HydrangeaNodeTransferTransport
    var transferStagingRoot: URL
    /// The app's single transcript mirror store, BORROWED like the lock engine below
    /// (HYDRANGEA_SDK_DESIGN §3.2), and defaulted to nil because every route except the one where
    /// the node owns mirroring leaves it unset. nil is the whole inertness argument: no mirror
    /// serving tier is composed and the transfer mirror source is left exactly as injected.
    var mirrorStore: TranscriptMirrorStore?
    /// The app's single lock engine, BORROWED — never constructed here (HYDRANGEA_SDK_DESIGN §3.2).
    /// One `HydrangeaLockManager` per process is what makes LOCKING §11's `reservedBySession`
    /// re-entrancy work, so a second instance would deadlock two Orchestra siblings under one
    /// supervisor. Deliberately undefaulted: a default would let "forgot to inject" compile silently.
    var lockEngine: HydrangeaLockManager
    /// Snapshotted with the node's dependencies; changing the compile-time default takes effect
    /// only for newly constructed nodes.
    var garbageCollectionMode: HydrangeaGCMode =
        HydrangeaGarbageCollectionActivation.shippingMode

    /// The embedding app's construction route (the memberwise shape, spelled out because Swift
    /// never makes a synthesized memberwise initializer public).
    public init(
        identityLoader: HydrangeaNodeIdentityLoader,
        pairedStoreFactory: HydrangeaPairedStoreFactory,
        pairedStoreURL: URL?,
        listenerFactory: HydrangeaListenerFactory,
        tailnetFactory: HydrangeaTailnetFactory,
        relayFactory: HydrangeaRelayFactory,
        hostFactory: HydrangeaHostFactory,
        clock: HydrangeaNodeClock,
        persistenceRuntime: HydrangeaPersistenceRuntime,
        hostBridge: any SyncHostBridge,
        migrationHook: any HydrangeaNodeMigrationHook,
        supplementalListeners: [any SyncListener],
        clientDependencies: HydrangeaNodeClientDependencies = .live,
        durabilityRuntimeFactory: HydrangeaDurabilityRuntimeFactory,
        durabilityEscrow: HydrangeaDurabilityEscrowSeam,
        ownerDeviceIDProvider: HydrangeaOwnerDeviceIDProvider,
        transferPersistence: any HydrangeaTransferPersistence,
        transferRepository: any HydrangeaTransferRepository,
        transferMirrorSource: any HydrangeaTransferMirrorSource,
        transferClaimProjection: any HydrangeaTransferClaimProjection,
        transferTransport: HydrangeaNodeTransferTransport,
        transferStagingRoot: URL,
        mirrorStore: TranscriptMirrorStore? = nil,
        lockEngine: HydrangeaLockManager,
        garbageCollectionMode: HydrangeaGCMode = HydrangeaGarbageCollectionActivation.shippingMode
    ) {
        self.identityLoader = identityLoader
        self.pairedStoreFactory = pairedStoreFactory
        self.pairedStoreURL = pairedStoreURL
        self.listenerFactory = listenerFactory
        self.tailnetFactory = tailnetFactory
        self.relayFactory = relayFactory
        self.hostFactory = hostFactory
        self.clock = clock
        self.persistenceRuntime = persistenceRuntime
        self.hostBridge = hostBridge
        self.migrationHook = migrationHook
        self.supplementalListeners = supplementalListeners
        self.clientDependencies = clientDependencies
        self.durabilityRuntimeFactory = durabilityRuntimeFactory
        self.durabilityEscrow = durabilityEscrow
        self.ownerDeviceIDProvider = ownerDeviceIDProvider
        self.transferPersistence = transferPersistence
        self.transferRepository = transferRepository
        self.transferMirrorSource = transferMirrorSource
        self.transferClaimProjection = transferClaimProjection
        self.transferTransport = transferTransport
        self.transferStagingRoot = transferStagingRoot
        self.mirrorStore = mirrorStore
        self.lockEngine = lockEngine
        self.garbageCollectionMode = garbageCollectionMode
    }

    static func live(
        hostObservation: any HydrangeaHostObservationDelegate,
        hostControl: (any HydrangeaHostControlDelegate)?,
        appMessages: (any HydrangeaAppMessageDelegate)? = nil,
        liveViews: (any HydrangeaLiveViewDelegate)? = nil,
        persistenceRoot: URL? = nil
    ) -> Self {
        let persistenceRuntime = persistenceRoot.map { HydrangeaPersistenceRuntime.live(root: $0) }
            ?? HydrangeaPersistenceRuntime.live
        return HydrangeaNodeServerDependencies(
            identityLoader: .live(secretStore: persistenceRuntime.identitySecretStore),
            pairedStoreFactory: .live,
            pairedStoreURL: persistenceRuntime.pairedDevicesURL,
            listenerFactory: persistenceRoot.map {
                .live(lanPortStore: HydrangeaPersistenceRuntime.lanPortStore(root: $0))
            } ?? .live,
            tailnetFactory: .live,
            relayFactory: .live(secretStore: persistenceRuntime.identitySecretStore),
            hostFactory: .live,
            clock: .continuous,
            persistenceRuntime: persistenceRuntime,
            hostBridge: HydrangeaHostDelegateBridge(
                observation: hostObservation, control: hostControl, appMessages: appMessages,
                liveViews: liveViews),
            migrationHook: HydrangeaNoopNodeMigrationHook(),
            supplementalListeners: [],
            durabilityRuntimeFactory: .live,
            durabilityEscrow: .live,
            ownerDeviceIDProvider: HydrangeaOwnerDeviceIDProvider(),
            transferPersistence: UnavailableHydrangeaTransferPersistence(),
            transferRepository: UnavailableHydrangeaTransferRepository(),
            transferMirrorSource: EmptyHydrangeaTransferMirrorSource(),
            transferClaimProjection: NoopHydrangeaTransferClaimProjection(),
            transferTransport: HydrangeaNodeTransferTransport(),
            transferStagingRoot: FileManager.default.temporaryDirectory
                .appendingPathComponent("hydrangea-transfers", isDirectory: true),
            // Standalone node construction has no app to borrow from, so `.live` supplies a fresh
            // engine. The monorepo never takes this path — it injects `AppStore.lockManager`.
            lockEngine: HydrangeaLockManager())
    }

    /// Tier 3 of the serve path, composed from the borrowed store — nil, and therefore absent from
    /// the fetch tiers entirely, on every route that injects no store.
    var mirrorServing: HydrangeaMirrorServing? {
        mirrorStore.map(HydrangeaMirrorServing.init(store:))
    }

    /// Swap the injected transfer mirror source for the store-backed one on the route that owns
    /// mirroring. A normalizer rather than a construction-site branch so that BOTH construction
    /// routes — the app's literal and `.live` — get the same rule; with no store this returns `self`
    /// unchanged, so whatever the caller injected (the app closure, or `Empty…`) is what runs.
    func withNodeOwnedTransferMirrorSource() -> HydrangeaNodeServerDependencies {
        guard let mirrorStore else { return self }
        var dependencies = self
        dependencies.transferMirrorSource = HydrangeaNodeTransferMirrorSource(store: mirrorStore)
        return dependencies
    }
}

private struct HydrangeaNoopNodeMigrationHook: HydrangeaNodeMigrationHook {
    func nodeServerDidCommit(_ lease: HydrangeaNodeServerLease) async {}
    func nodeGenerationWillStop(_ notice: HydrangeaNodeGenerationStopNotice) async {}
    func nodePairedDevicesChanged(_ devices: [HydrangeaPairedDevice]) async {}
}

struct HydrangeaCommittedServer: Sendable {
    let generationID: UInt64
    let revision: UInt64
    let configuration: HydrangeaNode.Configuration
    let identity: DeviceIdentity
    let store: any PairedDeviceStore
    let bridge: HydrangeaServerBridgeAdapter
    let host: SyncHost
    let transports: HydrangeaTransportManager
    /// The serving permit the generation committed with. `.running` is published for it, first
    /// or again, only while this permit is current.
    let permit: HydrangeaServingPermit
}

extension HydrangeaNode {
    func reconcileServerIfNeeded() async {
        guard await persistenceCoordinator.prepareAndRequireVerified(.serverPrerequisites) else {
            await reportServerPrerequisitesUnverified()
            return
        }
        // Each await below is its own lap: the 1034 soak's `reconcile.prereqs=23760 ms` could not
        // say which of them held the start. `reconcile.prereqs` itself is printed as their sum.
        nodeStartLaps?.lap("reconcile.persistenceGate")
        let notificationHold = serverRecoveryPolicy.beforeFailureHandled
        await persistenceCoordinator.setLiveFailureHandler { [weak self] source, message in
            if let notificationHold { await notificationHold() }
            await self?.persistenceServingFailed(source: source, message: message)
        }
        nodeStartLaps?.lap("reconcile.failureHandler")
        guard desiredRunning else { return }
        do {
            _ = try await transferEngine.start()
            nodeStartLaps?.lap("reconcile.transferEngine")
        } catch {
            await publishDurabilityDiagnostics(
                state: .off,
                producerGenerationID: nil,
                replicationGenerationID: nil,
                lastTickAt: durabilityDiagnosticLastTickAt,
                lastError: HydrangeaNodeFailure(
                    code: .durabilityUnavailable,
                    message: "Couldn't rebuild session-transfer claims: \(error.localizedDescription)"))
            return
        }
        // Resolve this device's identity before durability starts. Installing the runtime
        // recovers evictions and warms the verified-owner index, and every decision in there is
        // relative to this device; 0.8.1 (996) trapped on every launch that found an existing
        // store because the provider was installed only inside the generation loop below. The
        // loop loads the identity again for its own lease: one extra keychain read per
        // generation is the price of never holding a copy that an identity reset cannot reach.
        guard await resolveOwnerIdentityForDurability() else { return }
        nodeStartLaps?.lap("reconcile.identity")
        // The durability start laps its own awaits (`durability.*`). What it leaves for after the
        // server serves — the lock-fence pump and the measured storage publish — runs as
        // epoch-guarded follow-ups: a parked fence stays parked (the lock stays held) until the
        // pump has run, and the storage figures are flagged stale until the publish lands.
        await startDurabilityProducerIfNeeded()
        nodeStartLaps?.lapSum("reconcile.prereqs", of: HydrangeaNodeStartLaps.prerequisiteKeys)
        guard !serverReconcileInFlight,
              !serverTeardownInFlight,
              !serverResetInFlight
        else { return }
        serverReconcileInFlight = true
        defer {
            serverReconcileInFlight = false
            startingGenerationID = nil
        }

        while desiredRunning, committedServer == nil, !serverResetInFlight {
            // Every iteration, retries included, starts a generation only while every gate holds;
            // nothing here prepares one. A live failure reports itself and its recovery covers
            // it, so only an unexplained unverified gate is reported.
            guard await persistenceCoordinator.admitServing() != nil else {
                if serverRecovery == nil { await reportServerPrerequisitesUnverified() }
                return
            }
            guard desiredRunning, committedServer == nil, !serverResetInFlight else { return }
            let revision = desiredRevision
            let desiredConfiguration = configuration
            nextGenerationID &+= 1
            let generationID = nextGenerationID
            startingGenerationID = generationID
            await publishStartingDiagnostics(for: desiredConfiguration.transports.enabled)

            let identity: DeviceIdentity
            do {
                if let prefetchedIdentity {
                    identity = prefetchedIdentity
                    self.prefetchedIdentity = nil
                } else {
                    identity = try await serverDependencies.identityLoader.load()
                }
                serverDependencies.ownerDeviceIDProvider.install(identity.hostID)
            } catch {
                guard attemptIsCurrent(revision: revision, generationID: generationID) else {
                    continue
                }
                await publishServerDiagnostics(
                    state: .off,
                    activeTransports: [],
                    rows: diagnosticRows,
                    lastError: HydrangeaNodeFailure(
                        code: .identityUnavailable,
                        message: "Couldn't load the Hydrangea node identity: \(error.localizedDescription)"))
                return
            }
            guard attemptIsCurrent(revision: revision, generationID: generationID) else { continue }

            let store: any PairedDeviceStore
            if serverDependencies.pairedStoreFactory.persistenceCoordinatorOwned {
                store = await persistenceCoordinator.makePairedDeviceStore {
                    serverDependencies.pairedStoreFactory.makeStore(
                        serverDependencies.pairedStoreURL)
                }
            } else {
                store = serverDependencies.pairedStoreFactory.makeStore(
                    serverDependencies.pairedStoreURL)
            }
            let bridge = HydrangeaServerBridgeAdapter(
                node: self,
                generationID: generationID,
                hostBridge: serverDependencies.hostBridge,
                transferPayloadsAvailable: delegates.transferPayloads != nil,
                liveViews: delegates.liveViews,
                mirrorServing: serverDependencies.mirrorServing,
                storageAdvertisementProvider: { [durabilityRuntimeBox] in
                    await durabilityRuntimeBox.withRuntime { runtime in
                        guard let advertisement = await runtime.currentStorageAdvertisement()
                        else { return nil }
                        return toWire(advertisement)
                    } ?? nil
                })
            let pushRelay: PushRelayClient?
            do {
                pushRelay = try desiredConfiguration.transports.pushRelay.map {
                    try PushRelayClient(
                        config: PushRelayConfig(
                            baseURL: $0.baseURL, apnsEnv: $0.apnsEnvironment),
                        secretStore: serverDependencies.persistenceRuntime.relaySecretStore)
                }
            } catch {
                await bridge.retireBroadcasts()
                await publishServerDiagnostics(
                    state: .off,
                    activeTransports: [],
                    rows: diagnosticRows,
                    lastError: HydrangeaNodeFailure(
                        code: .identityUnavailable,
                        message: "Couldn't load the Hydrangea relay credential: \(error.localizedDescription)"))
                return
            }
            let host = serverDependencies.hostFactory.makeHost(
                identity,
                bridge,
                store,
                pushRelay,
                desiredConfiguration.transports.directPathEnabled,
                { [weak self] deviceID in
                    await self?.mintRelayMembership(
                        deviceID: deviceID, generationID: generationID)
                })

            let transports = await HydrangeaTransportManager.prepare(
                selection: desiredConfiguration.transports,
                hostName: desiredConfiguration.hostName,
                identity: identity,
                generationID: generationID,
                dependencies: serverDependencies,
                drills: drills,
                statusChanged: { [weak self] transport, state, message, loginURL in
                    await self?.transportStatusChanged(
                        generationID: generationID,
                        revision: revision,
                        transport: transport,
                        state: state,
                        message: message,
                        loginURL: loginURL)
                })

            guard attemptIsCurrent(revision: revision, generationID: generationID) else {
                await transports.abandon()
                await bridge.retireBroadcasts()
                continue
            }
            guard transports.hasViableListener else {
                let rows = transports.healthRows(now: serverDependencies.clock.now())
                await transports.abandon()
                await bridge.retireBroadcasts()
                guard attemptIsCurrent(revision: revision, generationID: generationID) else {
                    continue
                }
                await publishServerDiagnostics(
                    state: .off,
                    activeTransports: [],
                    rows: rows,
                    lastError: HydrangeaNodeFailure(
                        code: .noViableListener,
                        message: transports.noViableListenerMessage))
                return
            }

            // A LAN listener the host rebinds after it died may hold a new port: republish.
            // Installed before the start so no restart can precede it.
            await host.setListenerRestartHandler { [weak transports] restart in
                transports?.lanListenerRestarted(port: restart.port)
            }
            do {
                try await serverDependencies.hostFactory.startHost(host, transports.listener)
            } catch {
                let rows = transports.healthRowsAfterStart(
                    now: serverDependencies.clock.now())
                let allListenersFailed = transports.allListenersFailed
                await transports.abandon()
                await bridge.retireBroadcasts()
                guard attemptIsCurrent(revision: revision, generationID: generationID) else {
                    continue
                }
                await publishServerDiagnostics(
                    state: .off,
                    activeTransports: [],
                    rows: rows,
                    lastError: HydrangeaNodeFailure(
                        code: allListenersFailed ? .noViableListener : .hostStartFailed,
                        message: allListenersFailed
                            ? transports.noViableListenerMessage
                            : "Couldn't start remote access: \(error.localizedDescription)"))
                return
            }

            // The commit point. The permit is the coordinator's word, given in one actor turn, that
            // every gate verifies; it is checked again here, without a hop, and no await separates
            // that check from the commit below.
            let permit = await persistenceCoordinator.admitServing()
            guard let permit, persistenceCoordinator.permitIsCurrent(permit),
                  attemptIsCurrent(revision: revision, generationID: generationID)
            else {
                await serverDependencies.hostFactory.stopHost(host)
                await bridge.retireBroadcasts()
                await transports.retireCommitted()
                continue
            }

            let committed = HydrangeaCommittedServer(
                generationID: generationID,
                revision: revision,
                configuration: desiredConfiguration,
                identity: identity,
                store: store,
                bridge: bridge,
                host: host,
                transports: transports,
                permit: permit)
            committedServer = committed
            startingGenerationID = nil
            serverGenerationCommitted(generationID)
            if let afterCommit = serverRecoveryPolicy.afterCommit { await afterCommit(generationID) }
            // The one install that awaits comes before the final validation. Its handler checks
            // the generation itself, so installing it for a generation that is then retired is
            // harmless.
            _ = await durabilityRuntimeBox.withRuntime { runtime in
                runtime.advertisementDidChange = { [weak self, weak bridge] advertisement in
                    guard let self, let bridge,
                          let current = await self.currentCommittedServer(
                            expectedGenerationID: generationID),
                          current.bridge === bridge
                    else { return }
                    await bridge.publishStorageAdvertisement(toWire(advertisement))
                }
            }
            // The final validation and the `.running` publication: one synchronous call, so no
            // suspension separates them, and it reports what the publication's critical section
            // actually published.
            switch publishRunningIfServing(committed, permit: permit) {
            case .published:
                break
            case .revokedOnNode:
                // A stop, a transports restart, a reset or a failure's handler already revoked
                // the generation on this node; that path publishes the state it leaves behind
                // and tears the generation down. Continuing only re-checks whether to start
                // another generation.
                continue
            case .revokedByCoordinator(let revocation):
                // Revoked before the failure's handler has reached this node, even if only after
                // the validation's own checks: `.off` went out in place of `.running`, and the
                // generation is retired here, now, before anything is installed for it.
                await tearDownCommittedServer(
                    reason: Self.teardownReason(for: revocation), publishOff: false)
                return
            }
            // Each install below (the lease, the peer client) is gated by
            // `servingCommittedServer`, which consults the permit: a revocation after the
            // publication installs nothing more, and the failure's handler (or `stop()`) tears
            // the generation down.
            //
            // The paired-devices refresh and the app's `nodeServerDidCommit` fold are two
            // main-actor hops the committed client does not read: they run as one detached
            // follow-up, in that order, and the client starts beside them. The 1033 soak held
            // `node.start()` 18 s behind them while the main actor was saturated. The server is
            // committed and `.running` is published before this point, which is the only thing the
            // client's dial needs.
            nodeStartLaps?.lap("reconcile.generation")
            let lease = HydrangeaNodeServerLease(
                generationID: generationID,
                identity: identity,
                store: store,
                host: host)
            launchServerCommitFollowUp(generationID: generationID, lease: lease)
            nodeStartLaps?.lap("reconcile.followUpSpawn")
            // A detached start (`startDetachingServerCommitFollowUp`) leaves the follow-up to
            // `startSyncServer`; every other reconcile waits, so a restart, a recovery or a plain
            // `start()` still returns with the lease folded.
            let waitsForFollowUp = !startDetachesServerCommitFollowUp
            guard servingCommittedServer(expectedGenerationID: generationID) != nil else {
                if waitsForFollowUp { await serverCommitFollowUp?.value }
                continue
            }
            let clientTask = Task { [weak self] in
                guard let self else { return }
                await self.startCommittedClient(
                    server: committed,
                    expectedRevision: revision)
            }
            startingClientTask = clientTask
            await clientTask.value
            startingClientTask = nil
            if waitsForFollowUp { await serverCommitFollowUp?.value }
            guard currentCommittedServer(expectedGenerationID: generationID) != nil else { continue }
            return
        }
    }

    /// Starts the detached tail of a server commit: refresh the paired devices, then hand the
    /// app its lease (`nodeServerDidCommit`). Each is a main-actor hop that the node's own
    /// start never reads (the app's `syncHost`, `syncPairedStore` and paired list), so none of
    /// them gates the committed client or `start()`'s return.
    ///
    /// Ordering it keeps:
    /// - After the previous generation's follow-up: a later generation's lease must be the last
    ///   one folded, never overwritten by an earlier fold that was still queued on the main actor.
    /// - The hook runs only while the generation is still serving (checked after the refresh,
    ///   the await before it), so a stop or a failure that revoked it first folds no lease;
    ///   `tearDownCommittedServer` awaits this task before `nodeGenerationWillStop`, so a fold
    ///   already in flight lands before the app is told the generation is gone.
    ///
    /// Its own duration is logged as `nodeStart follow-up …`, since `start()` no longer carries it.
    func launchServerCommitFollowUp(generationID: UInt64, lease: HydrangeaNodeServerLease) {
        let previous = serverCommitFollowUp
        serverCommitFollowUp = Task { [weak self] in
            await previous?.value
            guard let self else { return }
            await self.runServerCommitFollowUp(generationID: generationID, lease: lease)
        }
    }

    private func runServerCommitFollowUp(
        generationID: UInt64, lease: HydrangeaNodeServerLease
    ) async {
        let started = ContinuousClock.now
        await refreshPairedDevices()
        let refreshed = ContinuousClock.now
        guard servingCommittedServer(expectedGenerationID: generationID) != nil else { return }
        await serverDependencies.migrationHook.nodeServerDidCommit(lease)
        let folded = ContinuousClock.now
        // One turn: the fold is marked landed and the client's ordering is read together, so the
        // client's commit either saw it landed (its own presence publication followed the fold)
        // or left its generation here, and the one republication below covers it.
        serverCommitFoldedGeneration = generationID
        if clientCommittedBeforeFoldGeneration == generationID {
            clientCommittedBeforeFoldGeneration = nil
            serverFoldPresenceRepublishCount += 1
            schedulePresencePublication()
        }
        serverRecoveryPolicy.log(
            .notice,
            "nodeStart follow-up generation \(generationID): "
                + "pairedDevices=\(HydrangeaNodeStartLaps.milliseconds(from: started, to: refreshed)) ms "
                + "serverDidCommit=\(HydrangeaNodeStartLaps.milliseconds(from: refreshed, to: folded)) ms")
    }

    /// A live mutation of a persistence gate did not verify. Serving stays fail-closed: the whole
    /// generation is torn down and the server published `.off` with the source named. Unlike 1024,
    /// which left the mesh dark until relaunch (a 2026-10-28 incident), `desiredRunning` is kept and a
    /// recovery loop re-verifies the failed source with backoff and restarts the generation once
    /// it verifies. A second failure while recovering restarts the backoff.
    ///
    /// The bound: in one actor turn, the coordinator revokes every serving permit, fails the gate
    /// and starts this handler. From then on, no node turn publishes `.running` for a generation
    /// committed before the failure, first or again: every server publication checks the
    /// committed generation's permit in the same critical section as it stores and yields the
    /// snapshot, and shows `.off` with the reason instead. The first lifecycle turn to run after
    /// the failure publishes `.off`: this handler's first turn, the reconcile's final validation
    /// (which then retires its generation itself), or any republication.
    ///
    /// One cleanup per generation, and fenced. A failure that arrives while the cleanup of the
    /// same generation is in flight joins it: it publishes its `.off` and adds its source to the
    /// recovery that cleanup starts, and no second handler runs beside it. Otherwise this
    /// handler's first turn moves the recovery epoch and records the generation committed now.
    /// After each await it goes on only while both still hold (`failureCleanupIsCurrent`). Once
    /// a stop, a restart or a newer failure has moved either, it invalidates no owner, closes no
    /// pairing, tears nothing down, starts no recovery and publishes nothing more: whoever moved
    /// them owns the server now.
    func persistenceServingFailed(
        source: HydrangeaPersistenceSourceID, message: String
    ) async {
        guard desiredRunning || committedServer != nil else { return }
        // The immediate part, in this first turn, before anything awaits. `desiredRevision`
        // moves, so the committed generation, if any, is no longer this node's current one and
        // nothing serves it. `.off` is published with the reason.
        desiredRevision &+= 1
        startingGenerationID = nil
        let failure = HydrangeaNodeFailure(
            code: .identityUnavailable,
            message: "Persistence gate \(source.rawValue) failed: \(message)")
        let reason = "persistence gate \(source) failed: \(message)"
        if var inFlight = serverFailureCleanup, failureCleanupIsCurrent(epoch: inFlight.epoch) {
            inFlight.failures.append(.init(source: source, message: message))
            serverFailureCleanup = inFlight
            serverRecoveryPolicy.log(
                .notice,
                "\(reason); joined the cleanup of "
                    + Self.describe(generation: inFlight.generationID))
            publishServerDiagnosticsNow(
                state: .off,
                activeTransports: [],
                rows: [],
                lastError: failure,
                offReason: reason + (desiredRunning ? "; recovering" : ""))
            return
        }
        // The recovery epoch moves, so an attempt of a recovery in flight, and any older
        // cleanup, is no longer current.
        serverRecoveryEpoch &+= 1
        let epoch = serverRecoveryEpoch
        serverFailureCleanup = HydrangeaServerFailureCleanup(
            epoch: epoch,
            generationID: committedServer?.generationID,
            failures: [.init(source: source, message: message)])
        publishServerDiagnosticsNow(
            state: .off,
            activeTransports: [],
            rows: [],
            lastError: failure,
            offReason: reason + (desiredRunning ? "; recovering" : ""))
        // The long part. Producer shutdown can drain outstanding operations first; nothing above
        // waits for it.
        await stopDurabilityProducer()
        guard failureCleanupIsCurrent(epoch: epoch) else {
            return endSupersededFailureCleanup(
                epoch: epoch, source: source, after: "producer shutdown")
        }
        serverDependencies.ownerDeviceIDProvider.invalidate()
        await closePairingState(reason: .serverRestarted, cancelHostSecret: true)
        guard failureCleanupIsCurrent(epoch: epoch) else {
            return endSupersededFailureCleanup(epoch: epoch, source: source, after: "pairing close")
        }
        // The teardown takes the generation down at once, so from here the cleanup expects none.
        serverFailureCleanup?.generationID = nil
        await tearDownCommittedServer(
            reason: .persistenceFailure(source: source, message: message), publishOff: false)
        guard failureCleanupIsCurrent(epoch: epoch), let finished = serverFailureCleanup else {
            return endSupersededFailureCleanup(epoch: epoch, source: source, after: "teardown")
        }
        serverFailureCleanup = nil
        // The recovery starts only now, so its restart can never be torn down by this handler's
        // own teardown. It covers every failure that joined, and the republication carries its
        // sources, the teardown's reason and the latest failure.
        let recovering = desiredRunning
        if recovering { beginServerRecovery(after: finished.failures) }
        let latest = finished.failures.last ?? .init(source: source, message: message)
        publishServerDiagnosticsNow(
            state: .off,
            activeTransports: [],
            rows: [],
            lastError: HydrangeaNodeFailure(
                code: .identityUnavailable,
                message: "Persistence gate \(latest.source.rawValue) failed: \(latest.message)"),
            offReason: "persistence gate \(latest.source) failed: \(latest.message)"
                + (recovering ? "; recovering" : ""))
    }

    /// The fence of the failure cleanup that moved the recovery epoch to `epoch`. True while it
    /// is still the cleanup in flight, no stop, newer failure or recovery has moved the epoch
    /// since, and the committed generation is the one it expects: the one committed when its
    /// failure arrived, or none once it has begun tearing that down.
    func failureCleanupIsCurrent(epoch: UInt64) -> Bool {
        guard let cleanup = serverFailureCleanup, cleanup.epoch == epoch,
              serverRecoveryEpoch == epoch
        else { return false }
        return committedServer?.generationID == cleanup.generationID
    }

    /// The gates a published `.off` names as being recovered: the recovery in flight's sources,
    /// then those of the failure cleanup still in flight, which has not started its recovery yet
    /// (it does only after the teardown), each once, in failure order. The cleanup counts only
    /// while it is current and the node wants to run, the two conditions under which it will
    /// start a recovery, so the first `.off` of a live failure already names its source.
    var recoveringSourcesForPublication: [HydrangeaPersistenceSourceID] {
        var sources = serverRecovery?.sources ?? []
        if desiredRunning, let cleanup = serverFailureCleanup,
           failureCleanupIsCurrent(epoch: cleanup.epoch)
        {
            for failure in cleanup.failures where !sources.contains(failure.source) {
                sources.append(failure.source)
            }
        }
        return sources
    }

    /// Where a fenced cleanup ends. It tears nothing down, starts no recovery and publishes
    /// nothing, because the stop, restart or newer failure that moved the state on owns the
    /// server now; it only logs that it stopped.
    func endSupersededFailureCleanup(
        epoch: UInt64, source: HydrangeaPersistenceSourceID, after step: String
    ) {
        if serverFailureCleanup?.epoch == epoch { serverFailureCleanup = nil }
        serverRecoveryPolicy.log(
            .notice,
            "cleanup after persistence gate \(source) failed superseded after \(step); "
                + "committed " + Self.describe(generation: committedServer?.generationID))
    }

    /// The reconcile's final validation and its `.running` publication. Synchronous, so no await
    /// separates them. The generation must still be this node's current one. Its permit is then
    /// decided inside the publication's critical section (`publishCurrentServerDiagnosticsNow`),
    /// under the lock every revocation takes, and the outcome of that section is what this
    /// returns: if the coordinator revoked the permit before the failure's handler reached this
    /// node, even after the checks here, `.off` went out with the reason instead of `.running`,
    /// and the caller retires the generation.
    func publishRunningIfServing(
        _ committed: HydrangeaCommittedServer, permit: HydrangeaServingPermit
    ) -> HydrangeaServingPublication {
        guard currentCommittedServer(expectedGenerationID: committed.generationID) != nil else {
            return .revokedOnNode
        }
        // Announcements held while no generation served go only to one still holding its permit.
        if persistenceCoordinator.permitIsCurrent(permit) {
            flushPendingDurabilityAnnouncements(to: committed.bridge)
        }
        serverRecoveryPolicy.beforeRunningPublication?(committed.generationID)
        let outcome = publishServerDiagnosticsNow(
            state: .running,
            activeTransports: committed.transports.activeTransportsAfterStart,
            rows: committed.transports.healthRowsAfterStart(now: serverDependencies.clock.now()),
            lastError: nil)
        switch outcome {
        case .published: return .published
        case .revoked(let revocation): return .revokedByCoordinator(revocation)
        }
    }

    /// Sets the server diagnostics to `.off` for a revoked permit, naming its cause; the
    /// publication's critical section calls it and publishes them before it ends.
    func markServingRevoked(_ revocation: HydrangeaServingRevocation) {
        diagnosticState = .off
        diagnosticActiveTransports = []
        diagnosticRows = []
        switch revocation {
        case .gate(let source, let message):
            diagnosticLastError = HydrangeaNodeFailure(
                code: .identityUnavailable,
                message: "Persistence gate \(source.rawValue) failed: \(message)")
            diagnosticOffReason = "persistence gate \(source) failed: \(message)"
        case .stop:
            diagnosticLastError = nil
            diagnosticOffReason = "torn down reason=\(HydrangeaServerTeardownReason.stop)"
        }
    }

    nonisolated static func teardownReason(
        for revocation: HydrangeaServingRevocation
    ) -> HydrangeaServerTeardownReason {
        switch revocation {
        case .gate(let source, let message): .persistenceFailure(source: source, message: message)
        case .stop: .stop
        }
    }

    func tearDownCommittedServer(
        reason: HydrangeaServerTeardownReason,
        publishOff: Bool,
        fileID: String = #fileID,
        line: Int = #line
    ) async {
        guard let committed = committedServer else {
            if publishOff {
                await publishServerDiagnostics(
                    state: .off,
                    activeTransports: [],
                    rows: [],
                    lastError: nil,
                    offReason: "torn down reason=\(reason)")
            }
            return
        }
        let client = committedClient
        committedServer = nil
        committedClient = nil
        startingClientGenerationID = nil
        serverTeardownInFlight = true
        // Logged before anything stops, so the host's and the peer client's own stop notices that
        // follow read as consequences of this line.
        serverRecoveryPolicy.log(
            .notice,
            "generation \(committed.generationID) torn down reason=\(reason) "
                + "caller=\(fileID):\(line)")
        diagnosticLastTeardownReason = "\(reason)"
        diagnosticLastTeardownAt = serverDependencies.clock.now()
        let startingClientTask = self.startingClientTask
        self.startingClientTask = nil
        startingClientTask?.cancel()
        await startingClientTask?.value
        // The detached server-commit follow-up lands before the app is told the generation is
        // going: a fold still in flight installs its lease first, and one that has not reached the
        // hook sees the revoked generation and folds nothing, so no lease outlives this teardown.
        await serverCommitFollowUp?.value
        drainCorrelations(generationID: committed.generationID)
        // Cancellation must reach every outbound pairing before callback teardown can suspend;
        // otherwise a pairing can durably pin after its generation has been invalidated.
        await cancelAndDrainOutboundPairingTasks(generationID: committed.generationID)
        _ = await durabilityRuntimeBox.withRuntime { runtime in
            runtime.advertisementDidChange = nil
        }
        await serverDependencies.migrationHook.nodeGenerationWillStop(
            HydrangeaNodeGenerationStopNotice(generationID: committed.generationID))
        if let client {
            await stopCommittedClient(client)
        }
        await serverDependencies.hostFactory.stopHost(committed.host)
        await committed.bridge.retireBroadcasts()
        // SyncHost.stop() above is the sole owner of the committed composite listener stop.
        // retireCommitted() only cancels transport bookkeeping and the tailnet runtime.
        await committed.transports.retireCommitted()
        serverTeardownInFlight = false
        if publishOff || !desiredRunning {
            await publishServerDiagnostics(
                state: .off,
                activeTransports: [],
                rows: [],
                lastError: nil,
                offReason: "torn down reason=\(reason)")
        }
    }

    /// Loads the identity and installs it as the owner-device id ahead of durability start-up,
    /// announcing it so the app can memoise the host id instead of re-reading the keychain.
    /// False means the caller must return: the identity could not be loaded (published exactly as
    /// the generation loop publishes it), or the world moved while the load was suspended.
    ///
    /// The load suspends the actor. A stop, a transports restart or an identity reset that lands
    /// meanwhile bumps `desiredRevision` and owns whatever identity comes next; installing the
    /// one this call loaded would put a stale — after a reset, a deleted — identity on the
    /// provider and announce it to the app. Nothing here is cached for the generation loop
    /// either: a cached copy is exactly the stale identity a reset could never reach.
    func resolveOwnerIdentityForDurability() async -> Bool {
        if serverDependencies.ownerDeviceIDProvider.isResolved() { return true }
        let revision = desiredRevision
        let identity: DeviceIdentity
        do {
            identity = try await serverDependencies.identityLoader.load()
        } catch {
            guard revision == desiredRevision else { return false }
            await publishServerDiagnostics(
                state: .off,
                activeTransports: [],
                rows: diagnosticRows,
                lastError: HydrangeaNodeFailure(
                    code: .identityUnavailable,
                    message: "Couldn't load the Hydrangea node identity: \(error.localizedDescription)"))
            return false
        }
        guard revision == desiredRevision, desiredRunning, !serverResetInFlight else { return false }
        if serverDependencies.ownerDeviceIDProvider.isResolved() { return true }
        serverDependencies.ownerDeviceIDProvider.install(identity.hostID)
        eventsContinuation.yield(.identityResolved(hostID: identity.hostID))
        return true
    }

    func attemptIsCurrent(revision: UInt64, generationID: UInt64) -> Bool {
        desiredRunning
            && desiredRevision == revision
            && startingGenerationID == generationID
            && !serverResetInFlight
            && committedServer == nil
    }

    func currentCommittedServer(
        expectedGenerationID: UInt64? = nil
    ) -> HydrangeaCommittedServer? {
        guard desiredRunning,
              !serverResetInFlight,
              let committedServer,
              committedServer.revision == desiredRevision,
              expectedGenerationID == nil
                || expectedGenerationID == committedServer.generationID
        else { return nil }
        return committedServer
    }

    /// The committed generation while it is this node's current one and its serving permit is
    /// still current. The reconcile asks this before each install (the lease, the peer client),
    /// so nothing is installed for a generation whose permit the coordinator has revoked, even
    /// in the hop before the failure's handler reaches this node. `currentCommittedServer` stays
    /// the ownership answer that request routing relies on: a revoked generation is still this
    /// node's, so its requests fail closed here instead of falling back to the host bridge.
    /// Never call this inside the serving revision's critical section: its lock is not recursive.
    func servingCommittedServer(expectedGenerationID: UInt64) -> HydrangeaCommittedServer? {
        guard let committed = currentCommittedServer(expectedGenerationID: expectedGenerationID),
              persistenceCoordinator.permitIsCurrent(committed.permit)
        else { return nil }
        return committed
    }

    func mintRelayMembership(
        deviceID: String,
        generationID: UInt64
    ) async -> WireRelayMembership? {
        guard let committedServer = currentCommittedServer(
            expectedGenerationID: generationID)
        else { return nil }
        return await committedServer.transports.mintRelayMembership(deviceID: deviceID)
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

// MARK: - Server recovery and the run watchdog (2026-10-28 incident)
//
// On 2026-10-28 a live persistence-gate failure tore a peer's whole generation down — outbound
// client first, then the host and its listener — published `.off` and wrote nothing persisted.
// The process stayed alive and dark on the mesh for six hours; peers saw only "connection
// refused". Every teardown now logs its reason and caller, a live persistence failure recovers
// once its gate verifies again, and a watchdog restarts a server that is wanted but absent.

extension HydrangeaNode {
    /// Tests inject a manual clock, sleeps and a capturing log sink. The coordinator's gate
    /// failure lines go to the same sink, so one capture reads cause and effect.
    func setServerRecoveryPolicy(_ policy: HydrangeaServerRecoveryPolicy) async {
        serverRecoveryPolicy = policy
        await persistenceCoordinator.setGateFailureLog { policy.log(.error, $0) }
    }

    /// The silent early return of 1024 (`reconcileServerIfNeeded` with a gate failed): publish
    /// `.off` naming every unverified gate, and log it.
    func reportServerPrerequisitesUnverified() async {
        guard desiredRunning, committedServer == nil else { return }
        let unverified = await persistenceCoordinator.statuses().filter {
            $0.state != .verified && $0.state != .unused
        }
        let detail = unverified.map { status in
            "\(status.source)(\(status.state)"
                + (status.failure.map { ": \($0.message)" } ?? "") + ")"
        }.joined(separator: ", ")
        let reason = "persistence gates not verified: \(detail)"
        serverRecoveryPolicy.log(
            .notice,
            "server not started: \(reason)"
                + (serverRecovery != nil ? "; recovery continues" : ""))
        await publishServerDiagnostics(
            state: .off,
            activeTransports: [],
            rows: [],
            lastError: diagnosticLastError ?? HydrangeaNodeFailure(
                code: .identityUnavailable,
                message: "Persistence gates not verified: \(detail)"),
            offReason: reason)
    }

    /// True while the recovery that owns `epoch` is the current one: not ended by a commit or a
    /// stop, and no newer live failure has moved the epoch since.
    func serverRecoveryIsCurrent(_ epoch: UInt64) -> Bool {
        serverRecovery?.epoch == epoch && serverRecoveryEpoch == epoch
    }

    /// Starts — or, after a second live failure, restarts from the first step — the backoff loop
    /// that re-verifies the failed sources and restarts the server. The loop is background work
    /// (`HydrangeaBackgroundWork`): once cancelled it starts no preparation, and `stop()` drains
    /// the ones it has in flight. Ended by the next committed generation or by `stop()`.
    /// `failures` are those one cleanup covered: its own, then each that joined it.
    func beginServerRecovery(after failures: [HydrangeaServerFailureCleanup.Failure]) {
        let previous = serverRecovery
        var sources = previous?.sources ?? []
        for failure in failures where !sources.contains(failure.source) {
            sources.append(failure.source)
        }
        // The superseded loop ends at its next currency check. Cancelling it also ends a
        // reconcile of its that is waiting on a transport.
        previous?.task?.cancel()
        serverRecoveryEpoch &+= 1
        let epoch = serverRecoveryEpoch
        let policy = serverRecoveryPolicy
        let causes = failures.map { "persistence gate \($0.source) failed: \($0.message)" }
            .joined(separator: "; ")
        policy.log(
            .notice,
            "server recovery \(previous == nil ? "started" : "restarted") after \(causes); "
                + "first attempt in " + Self.describe(policy.backoff(attempt: 1)))
        var state = HydrangeaServerRecoveryState(epoch: epoch, sources: sources)
        state.task = Task { [weak self] in
            await HydrangeaBackgroundWork.$isActive.withValue(true) {
                var attempt = 1
                while !Task.isCancelled {
                    do { try await policy.sleep(policy.backoff(attempt: attempt)) } catch { return }
                    guard let node = self, await node.serverRecoveryAttempt(epoch: epoch) else {
                        return
                    }
                    attempt += 1
                }
            }
        }
        serverRecovery = state
    }

    /// One recovery attempt. True keeps the loop going. Every step after an await re-checks that
    /// this recovery is current, so a superseded or stopped attempt neither starts another
    /// preparation nor reconciles.
    func serverRecoveryAttempt(epoch: UInt64) async -> Bool {
        guard serverRecoveryIsCurrent(epoch), var recovery = serverRecovery else { return false }
        // A generation the failure revoked can still be committed while its teardown runs; only a
        // current one means the server is running.
        guard desiredRunning, currentCommittedServer() == nil else {
            endServerRecovery()
            return false
        }
        recovery.attempts += 1
        serverRecovery = recovery
        let attempt = recovery.attempts
        let names = recovery.sources.map { "\($0)" }.joined(separator: ",")
        serverRecoveryPolicy.log(
            .notice, "server recovery attempt \(attempt): re-verifying persistence gate \(names)")
        await publishCurrentServerDiagnostics()

        var unverified: [HydrangeaPersistenceSourceID] = []
        for source in recovery.sources {
            guard serverRecoveryIsCurrent(epoch) else { return false }
            if !(await persistenceCoordinator.reverifyFailedSource(source)) {
                unverified.append(source)
            }
        }
        guard serverRecoveryIsCurrent(epoch), desiredRunning else { return false }
        guard unverified.isEmpty else {
            var details: [String] = []
            for source in unverified {
                let failure = await persistenceCoordinator.status(for: source)?.failure
                details.append("\(source)(\(failure?.message ?? "no failure recorded"))")
            }
            recordServerRecoveryFailure(
                attempt: attempt,
                detail: "persistence gate still does not verify: "
                    + details.joined(separator: ", "))
            return true
        }

        serverRecoveryPolicy.log(
            .notice,
            "server recovery attempt \(attempt): persistence gate \(names) verified; "
                + "restarting the server")
        serverRecovery?.reconciling = true
        await reconcileServerIfNeeded()
        // A committed generation ended the recovery; a new live failure restarted it; a stop
        // ended it.
        guard serverRecoveryIsCurrent(epoch) else { return false }
        serverRecovery?.reconciling = false
        guard currentCommittedServer() == nil else {
            endServerRecovery()
            return false
        }
        recordServerRecoveryFailure(
            attempt: attempt,
            detail: "the server did not start: "
                + (diagnosticOffReason ?? diagnosticLastError?.message ?? "no reason recorded"))
        return true
    }

    /// Error for each of the first `unthrottledFailureLogs` failures, then at most one a minute.
    func recordServerRecoveryFailure(attempt: Int, detail: String) {
        guard var recovery = serverRecovery else { return }
        let policy = serverRecoveryPolicy
        recovery.failures += 1
        let now = policy.now()
        if recovery.failures <= policy.unthrottledFailureLogs
            || recovery.lastFailureLog.map({ now - $0 >= policy.failureLogInterval }) ?? true
        {
            recovery.lastFailureLog = now
            policy.log(
                .error,
                "server recovery attempt \(attempt) failed: \(detail); next attempt in "
                    + Self.describe(policy.backoff(attempt: attempt + 1))
                    + " failures=\(recovery.failures)")
        }
        serverRecovery = recovery
    }

    /// Called with the generation just committed: whoever started it, recovery is over.
    func serverGenerationCommitted(_ generationID: UInt64) {
        serverDarkSince = nil
        guard let recovery = serverRecovery else { return }
        serverRecoveryPolicy.log(
            .notice,
            "generation \(generationID) committed; server recovery ended "
                + "attempts=\(recovery.attempts)")
        endServerRecovery()
    }

    /// The recovery's self-completion path (a commit, or an attempt that finds the server
    /// running). It can run on the loop's own task inside its reconcile, so it never cancels the
    /// loop there; that loop ends at its next currency check.
    func endServerRecovery() {
        guard let recovery = serverRecovery else { return }
        serverRecovery = nil
        if !recovery.reconciling { recovery.task?.cancel() }
    }

    /// The external stop: ends and cancels the recovery, so none of its attempts is current any
    /// more and it starts no new preparation. Synchronous so `stop()` can call it before its
    /// first await. Returns the loop for `stop()` to await, unless it is inside its reconcile,
    /// which can wait on a transport login; `stop()` drains that reconcile's preparations
    /// through the coordinator instead. The recovery epoch moves and the failure cleanup in
    /// flight, if any, is dropped, so that cleanup is fenced off even when it had no generation
    /// to retire: after the stop it tears nothing down and starts no recovery.
    func endServerRecoveryForStop() -> Task<Void, Never>? {
        serverRecoveryEpoch &+= 1
        serverFailureCleanup = nil
        guard let recovery = serverRecovery else { return nil }
        serverRecovery = nil
        recovery.task?.cancel()
        return recovery.reconciling ? nil : recovery.task
    }

    /// The run invariant: while `desiredRunning`, a server must exist or be on its way. Guards any
    /// stop-without-start path, present or future. Background work, like the recovery.
    func startServerWatchdog() {
        guard serverWatchdogTask == nil else { return }
        let policy = serverRecoveryPolicy
        serverDarkSince = nil
        serverWatchdogTask = Task { [weak self] in
            await HydrangeaBackgroundWork.$isActive.withValue(true) {
                while !Task.isCancelled {
                    do { try await policy.watchdogSleep(policy.watchdogCheckInterval) } catch {
                        return
                    }
                    guard let node = self else { return }
                    await node.serverWatchdogCheck()
                }
            }
        }
    }

    func stopServerWatchdog() {
        serverWatchdogTask?.cancel()
        serverWatchdogTask = nil
        serverDarkSince = nil
    }

    /// Fires when the server has been wanted, absent and unattended — no reconcile, teardown,
    /// reset or persistence recovery in flight — for `watchdogGrace`; then waits a whole grace
    /// again before it can fire twice.
    func serverWatchdogCheck() async {
        let policy = serverRecoveryPolicy
        guard desiredRunning, committedServer == nil, !serverReconcileInFlight,
              !serverTeardownInFlight, !serverResetInFlight, serverRecovery == nil
        else {
            serverDarkSince = nil
            return
        }
        let now = policy.now()
        guard let since = serverDarkSince else {
            serverDarkSince = now
            return
        }
        guard now - since >= policy.watchdogGrace else { return }
        serverDarkSince = nil
        policy.log(
            .error,
            "server watchdog: desired running with no server for at least "
                + "\(Self.describe(now - since)) state=\(diagnosticState) "
                + "offReason=\(diagnosticOffReason ?? diagnosticLastError?.message ?? "none"); "
                + "reconciling")
        await reconcileServerIfNeeded()
    }

    nonisolated static func describe(_ duration: Duration) -> String {
        "\(duration.components.seconds)s"
    }

    nonisolated static func describe(_ selection: TransportSelection) -> String {
        "[" + ListenerTransport.allCases.filter(selection.enabled.contains)
            .map(\.rawValue).joined(separator: ",") + "]"
    }

    nonisolated static func describe(generation: UInt64?) -> String {
        generation.map { "generation \($0)" } ?? "no generation"
    }
}

/// Why a committed generation was torn down. Logged with the generation and caller, and kept as
/// `HydrangeaServerDiagnostics.lastTeardownReason`.
public enum HydrangeaServerTeardownReason: Sendable, Equatable, CustomStringConvertible {
    /// The owner stopped the node.
    case stop
    /// The transport selection changed; the cause names the change or who asked for it.
    case restartTransports(cause: String)
    /// Identity and pairings were reset.
    case identityReset
    /// A live mutation of a persistence gate did not verify.
    case persistenceFailure(source: HydrangeaPersistenceSourceID, message: String)

    public var description: String {
        switch self {
        case .stop: "stop"
        case .restartTransports(let cause): "restartTransports(\(cause))"
        case .identityReset: "identityReset"
        case .persistenceFailure(let source, let message):
            "persistenceFailure(source=\(source) message=\(message))"
        }
    }
}

/// What the reconcile's final validation found.
enum HydrangeaServingPublication {
    /// `.running` is published.
    case published
    /// The generation is no longer this node's current one: a stop, a transports restart, a
    /// reset or a failure's handler revoked it, and that path tears it down.
    case revokedOnNode
    /// The coordinator revoked the permit before this node knew; `.off` is published.
    case revokedByCoordinator(HydrangeaServingRevocation)
}

/// What the server publication choke point actually published.
enum HydrangeaServerPublicationOutcome: Equatable {
    /// The snapshot went out as the node's diagnostics stood, `.running` included.
    case published
    /// The committed generation's permit was revoked, so `.off` with the revocation's reason
    /// went out in place of `.running`.
    case revoked(HydrangeaServingRevocation)
}

/// The failure cleanup in flight (`persistenceServingFailed`); nil when none is. At most one runs
/// per generation: a failure for the generation it retires joins it.
struct HydrangeaServerFailureCleanup {
    struct Failure {
        let source: HydrangeaPersistenceSourceID
        let message: String
    }

    /// The recovery epoch this cleanup moved to. It is current only while the node's epoch
    /// still matches; a stop or a newer failure moves it.
    let epoch: UInt64
    /// The generation the cleanup expects to be committed: the one committed when its failure
    /// arrived (nil if none was), and nil once it has begun tearing that down.
    var generationID: UInt64?
    /// Its own failure first, then each one that joined, in arrival order.
    var failures: [Failure]
}

/// The persistence-failure recovery in flight; nil when none is.
struct HydrangeaServerRecoveryState {
    /// Matches the node's `serverRecoveryEpoch` while this recovery is current. A live failure
    /// moves the epoch as soon as the node handles it; the recovery it starts takes a newer one.
    let epoch: UInt64
    /// Every source that failed live since the recovery began, in failure order.
    var sources: [HydrangeaPersistenceSourceID]
    var attempts = 0
    var failures = 0
    var lastFailureLog: ContinuousClock.Instant?
    var task: Task<Void, Never>?
    /// The loop is inside its own `reconcileServerIfNeeded`, which must not cancel it and which
    /// `stop()` does not await.
    var reconciling = false
}

/// Persisted node-lifecycle lines: teardowns, recovery, the watchdog and gate failures. They go
/// to `SyncHost`'s own `mesh-lifecycle` logger (its listener supervision's default sink), so one
/// incident reads from one category.
func writeServerLifecycleLog(_ level: HydrangeaServerRecoveryPolicy.LogLevel, _ message: String) {
    switch level {
    case .notice: SyncListenerSupervisionPolicy.standard.log(.notice, message)
    case .error: SyncListenerSupervisionPolicy.standard.log(.error, message)
    }
}

/// How the node recovers from a live persistence failure and watches its run invariant: 5 s,
/// 10 s, 20 s, 40 s, then every 60 s, never giving up while the node should run; errors for the
/// first three failures, then at most one a minute. The watchdog checks every 10 s and fires after
/// 30 s with no server. Separate from `HydrangeaNodeClock` so a test probing the node clock never
/// meets these sleeps.
struct HydrangeaServerRecoveryPolicy: Sendable {
    enum LogLevel: Sendable { case notice, error }

    var initialBackoff: Duration = .seconds(5)
    var maxBackoff: Duration = .seconds(60)
    var unthrottledFailureLogs = 3
    var failureLogInterval: Duration = .seconds(60)
    var watchdogCheckInterval: Duration = .seconds(10)
    var watchdogGrace: Duration = .seconds(30)
    var sleep: @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }
    var watchdogSleep: @Sendable (Duration) async throws -> Void = {
        try await Task.sleep(for: $0)
    }
    var now: @Sendable () -> ContinuousClock.Instant = { ContinuousClock.now }
    var log: @Sendable (LogLevel, String) -> Void = { writeServerLifecycleLog($0, $1) }
    /// Test seam, nil in production: awaited right after a generation commits and before its
    /// permit is re-validated, so a test can land a live failure in that window.
    var afterCommit: (@Sendable (UInt64) async -> Void)?
    /// Test seam, nil in production: awaited by a live failure's notification before it reaches
    /// the node, so a test can hold the coordinator's revocation ahead of the handler.
    var beforeFailureHandled: (@Sendable () async -> Void)?
    /// Test seam, nil in production: called by the reconcile's final validation after its checks
    /// and before the publication's critical section, so a test can land a revocation between
    /// them. Synchronous like the validation itself, and never called inside the section.
    var beforeRunningPublication: (@Sendable (UInt64) -> Void)?

    static let standard = HydrangeaServerRecoveryPolicy()

    /// The wait before attempt `attempt` (1-based): doubling from `initialBackoff`, capped.
    func backoff(attempt: Int) -> Duration {
        let doublings = max(0, min(attempt - 1, 30))
        return min(initialBackoff * (1 << doublings), maxBackoff)
    }
}
