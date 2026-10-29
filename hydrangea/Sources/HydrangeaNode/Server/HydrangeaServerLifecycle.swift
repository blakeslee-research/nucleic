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
}

extension HydrangeaNode {
    func reconcileServerIfNeeded() async {
        guard await persistenceCoordinator.prepareAndRequireVerified(.serverPrerequisites) else { return }
        await persistenceCoordinator.setLiveFailureHandler { [weak self] source, message in
            await self?.persistenceServingFailed(source: source, message: message)
        }
        guard desiredRunning else { return }
        do {
            _ = try await transferEngine.start()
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
        await startDurabilityProducerIfNeeded()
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

            guard attemptIsCurrent(revision: revision, generationID: generationID) else {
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
                transports: transports)
            committedServer = committed
            startingGenerationID = nil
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
            flushPendingDurabilityAnnouncements(to: bridge)
            let rows = transports.healthRowsAfterStart(now: serverDependencies.clock.now())
            let activeTransports = transports.activeTransportsAfterStart

            await publishServerDiagnostics(
                state: .running,
                activeTransports: activeTransports,
                rows: rows,
                lastError: nil)
            await refreshPairedDevices()
            guard currentCommittedServer(expectedGenerationID: generationID) != nil else {
                return
            }
            let lease = HydrangeaNodeServerLease(
                generationID: generationID,
                identity: identity,
                store: store,
                host: host)
            await serverDependencies.migrationHook.nodeServerDidCommit(lease)
            guard currentCommittedServer(expectedGenerationID: generationID) != nil else { continue }
            let clientTask = Task { [weak self] in
                guard let self else { return }
                await self.startCommittedClient(
                    server: committed,
                    expectedRevision: revision)
            }
            startingClientTask = clientTask
            await clientTask.value
            startingClientTask = nil
            guard currentCommittedServer(expectedGenerationID: generationID) != nil else { continue }
            return
        }
    }

    func persistenceServingFailed(
        source: HydrangeaPersistenceSourceID, message: String
    ) async {
        guard desiredRunning || committedServer != nil else { return }
        desiredRevision &+= 1
        startingGenerationID = nil
        await stopDurabilityProducer()
        serverDependencies.ownerDeviceIDProvider.invalidate()
        await closePairingState(reason: .serverRestarted, cancelHostSecret: true)
        await tearDownCommittedServer(publishOff: false)
        await publishServerDiagnostics(
            state: .off,
            activeTransports: [],
            rows: [],
            lastError: HydrangeaNodeFailure(
                code: .identityUnavailable,
                message: "Persistence gate \(source.rawValue) failed: \(message)"))
    }

    func tearDownCommittedServer(publishOff: Bool) async {
        guard let committed = committedServer else {
            if publishOff {
                await publishServerDiagnostics(
                    state: .off,
                    activeTransports: [],
                    rows: [],
                    lastError: nil)
            }
            return
        }
        let client = committedClient
        committedServer = nil
        committedClient = nil
        startingClientGenerationID = nil
        serverTeardownInFlight = true
        let startingClientTask = self.startingClientTask
        self.startingClientTask = nil
        startingClientTask?.cancel()
        await startingClientTask?.value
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
                lastError: nil)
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
