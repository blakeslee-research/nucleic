import Foundation
import NucleicProtocol
import Testing

@testable import NucleicCore

@MainActor
struct AppStoreHydrangeaFixture {
    let repo: GitTestRepo
    let database: GRDBMetadataStore
    let store: AppStore

    /// `controlled` puts the repo under the Control base so `Project.isNucleicControlled` holds —
    /// the precondition for Orchestra fan-outs, which the Phase 3 lock matrix needs to exercise
    /// LOCKING §11 re-entrancy on the node route.
    init(rollout: HydrangeaNodeRollout, controlled: Bool = false) async throws {
        let repo = try await GitTestRepo(controlled: controlled)
        let database = try GRDBMetadataStore(path: nil)
        let worktrees = GitWorktreeManager(now: {
            Date(timeIntervalSince1970: 1_700_000_000)
        })
        let transcriptsDir = URL(fileURLWithPath: (repo.container as NSString)
            .appendingPathComponent("transcripts"))
        self.repo = repo
        self.database = database
        self.store = AppStore.$hydrangeaNodeRolloutOverride.withValue(rollout) {
            AppStore(
                database: database,
                worktrees: worktrees,
                transcriptsDir: transcriptsDir,
                now: { Date(timeIntervalSince1970: 1_700_000_000) }
            ) { _ in
                ScriptedBackend { events, _ in
                    events.emit(.runFinished(RunFinished(outcome: .completed)))
                }
            }
        }
    }

    func seedRemoteArtifacts(deviceID: String) async throws -> SessionID {
        let sessionID = SessionID(rawValue: "leave-mesh-\(deviceID)")
        _ = try await store.mirrorStore.writeFull(
            sessionID,
            sourceDeviceID: deviceID,
            header: SessionHeader(
                sessionID: sessionID,
                backend: .claudeCode,
                worktree: repo.container,
                createdAt: Date(timeIntervalSince1970: 1_700_000_000)),
            events: [])
        _ = try await database.ingestCasts([WireCast(
            originHostID: deviceID,
            channel: "leave-mesh-test",
            castSeq: 1,
            mode: .stream,
            typeID: "test.leave-mesh",
            payload: Data([1]),
            sentAt: Date(timeIntervalSince1970: 1_700_000_000),
        )])
        return sessionID
    }

    func hasMirror(sessionID: SessionID) async -> Bool {
        await store.mirrorStore.has(sessionID)
    }

    func hasCasts(deviceID: String) async throws -> Bool {
        let casts = try await database.castsAfter(
            origin: deviceID,
            channel: "leave-mesh-test",
            afterSeq: 0)
        return !casts.isEmpty
    }

    func cleanup() { repo.cleanup() }
}

private struct AppLifecycleFailure: LocalizedError, Sendable {
    let errorDescription: String?
}

actor AppNodeSuspensionGate {
    private var arrivals = 0
    private var released = false
    private var waiters: [CheckedContinuation<Void, Never>] = []
    private var arrivalWaiters: [(Int, CheckedContinuation<Void, Never>)] = []

    func wait() async {
        arrivals += 1
        let ready = arrivalWaiters.filter { arrivals >= $0.0 }
        arrivalWaiters.removeAll { arrivals >= $0.0 }
        for (_, waiter) in ready { waiter.resume() }
        guard !released else { return }
        await withCheckedContinuation { waiters.append($0) }
    }

    func waitUntilReached(_ count: Int = 1) async {
        guard arrivals < count else { return }
        await withCheckedContinuation { arrivalWaiters.append((count, $0)) }
    }

    func release() {
        released = true
        let pending = waiters
        waiters.removeAll()
        for waiter in pending { waiter.resume() }
    }
}

actor AppNodeCounterSignal {
    private var count = 0
    private var waiters: [(Int, CheckedContinuation<Void, Never>)] = []

    func record() {
        count += 1
        let ready = waiters.filter { count >= $0.0 }
        waiters.removeAll { count >= $0.0 }
        for (_, waiter) in ready { waiter.resume() }
    }

    func waitUntilCount(_ expected: Int = 1) async {
        guard count < expected else { return }
        await withCheckedContinuation { waiters.append((expected, $0)) }
    }

    func value() -> Int { count }
}

actor AppNodeClockProbe {
    struct Snapshot: Sendable, Equatable {
        let started: Int
        let cancelled: Int
        let completed: Int
        let outstanding: Int
    }

    private struct Sleeper {
        let duration: Duration
        let continuation: CheckedContinuation<Void, Error>
    }

    private var started = 0
    private var cancelled = 0
    private var completed = 0
    private var sleepers: [UUID: Sleeper] = [:]
    private var arrivalWaiters: [(Int, CheckedContinuation<Void, Never>)] = []

    func sleep(_ duration: Duration) async throws {
        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                started += 1
                sleepers[id] = Sleeper(duration: duration, continuation: continuation)
                let ready = arrivalWaiters.filter { started >= $0.0 }
                arrivalWaiters.removeAll { started >= $0.0 }
                for (_, waiter) in ready { waiter.resume() }
            }
        } onCancel: {
            Task { await self.cancel(id) }
        }
    }

    func waitUntilSleeping(_ count: Int = 1) async {
        guard started < count else { return }
        await withCheckedContinuation { arrivalWaiters.append((count, $0)) }
    }

    func releaseOne(duration: Duration) {
        guard let (id, sleeper) = sleepers.first(where: { $0.value.duration == duration })
        else { return }
        sleepers[id] = nil
        completed += 1
        sleeper.continuation.resume()
    }

    func snapshot() -> Snapshot {
        Snapshot(
            started: started,
            cancelled: cancelled,
            completed: completed,
            outstanding: sleepers.count)
    }

    private func cancel(_ id: UUID) {
        guard let sleeper = sleepers.removeValue(forKey: id) else { return }
        cancelled += 1
        sleeper.continuation.resume(throwing: CancellationError())
    }
}

final class AppLifecycleListener: SyncListener, @unchecked Sendable {
    enum Mode: Sendable {
        case succeeds
        case fails(String)
    }

    struct Snapshot: Sendable, Equatable {
        let startCalls: Int
        let stopCalls: Int
        let stopEntered: Bool
        let isLive: Bool
    }

    private let mode: Mode
    private let blockOnStop: Bool
    private let lock = NSLock()
    private let stopRelease = DispatchSemaphore(value: 0)
    private var continuation: AsyncStream<any FrameChannel>.Continuation?
    private var startCalls = 0
    private var stopCalls = 0
    private var stopEntered = false
    private var isLive = false

    init(mode: Mode = .succeeds, blockOnStop: Bool = false) {
        self.mode = mode
        self.blockOnStop = blockOnStop
    }

    func start() throws -> AsyncStream<any FrameChannel> {
        lock.withLock { startCalls += 1 }
        if case .fails(let message) = mode {
            throw AppLifecycleFailure(errorDescription: message)
        }
        lock.withLock { isLive = true }
        return AsyncStream { continuation in
            self.lock.withLock { self.continuation = continuation }
        }
    }

    func stop() {
        let stream = lock.withLock { () -> AsyncStream<any FrameChannel>.Continuation? in
            stopCalls += 1
            stopEntered = true
            isLive = false
            defer { continuation = nil }
            return continuation
        }
        stream?.finish()
        if blockOnStop { stopRelease.wait() }
    }

    func releaseStop() { stopRelease.signal() }

    func snapshot() -> Snapshot {
        lock.withLock {
            Snapshot(
                startCalls: startCalls,
                stopCalls: stopCalls,
                stopEntered: stopEntered,
                isLive: isLive)
        }
    }
}

final class AppStoreMigrationHookProbe: HydrangeaNode2aMigrationHook, @unchecked Sendable {
    struct LeaseSnapshot: Sendable, Equatable {
        let generationID: UInt64
        let identityHostID: String
        let hostMatches: Bool
        let storeMatches: Bool
    }

    /// Whether the app's *client-dependent* slice (transcript sync / replication) and the legacy
    /// app-owned `PeerClient` were live at a given hook point. Sampled at the forwarded edge of a
    /// commit so the matrix can tell "the compatibility hook started an app client" apart from
    /// "the node committed its own client and only then did app bindings install".
    struct AppSliceSample: Sendable, Equatable {
        let sliceLive: Bool
        let durabilityState: HydrangeaDurabilityState
        let legacyPeerClient: Bool
    }

    private let forwarding: any HydrangeaNode2aMigrationHook
    private weak var runtime: AppHydrangeaNodeRuntime?
    private weak var appStore: AppStore?
    private let lock = NSLock()
    private var commits: [LeaseSnapshot] = []
    private var clientCommits: [UInt64] = []
    private var stopCalls: [UInt64] = []
    private var stopOwnerships: [HydrangeaNodeClientOwnership] = []
    private var serverCommitSample: AppSliceSample?
    private var clientCommitSample: AppSliceSample?

    init(
        forwarding: any HydrangeaNode2aMigrationHook,
        runtime: AppHydrangeaNodeRuntime,
        appStore: AppStore? = nil
    ) {
        self.forwarding = forwarding
        self.runtime = runtime
        self.appStore = appStore
    }

    func nodeServerDidCommit(_ lease: HydrangeaNodeServerLease) async {
        let matches = runtime?.leaseMatches(lease) ?? (false, false)
        lock.withLock {
            commits.append(LeaseSnapshot(
                generationID: lease.generationID,
                identityHostID: lease.identity.hostID,
                hostMatches: matches.0,
                storeMatches: matches.1))
        }
        runtime?.record("migration.didCommit")
        await forwarding.nodeServerDidCommit(lease)
        runtime?.record("migration.didCommit.forwarded")
        // Sampled *after* the forwarded body: under `.server` the compatibility hook starts the
        // app-owned client inside this call, so the marker lands here. Under `.client` it must not.
        let sample = await sampleAppSlice()
        lock.withLock { serverCommitSample = sample }
        if sample.legacyPeerClient { runtime?.record("app.legacyClientStarted") }
    }

    func nodeClientDidCommit(_ lease: HydrangeaNodeClientCompatibilityLease) async {
        lock.withLock { clientCommits.append(lease.generationID) }
        runtime?.record("migration.clientDidCommit")
        await forwarding.nodeClientDidCommit(lease)
        runtime?.record("migration.clientDidCommit.forwarded")
        let sample = await sampleAppSlice()
        lock.withLock { clientCommitSample = sample }
        if sample.sliceLive { runtime?.record("app.nodeClientBindingsInstalled") }
    }

    /// Explicit so the spy stops inheriting the protocol-extension default that routes every
    /// generation stop to the deprecated `nodeServerWillStop`. Under `.client` that default would
    /// drive the *compatibility* stop slice instead of the node-owned one.
    func nodeGenerationWillStop(_ notice: HydrangeaNodeGenerationStopNotice) async {
        lock.withLock { stopOwnerships.append(notice.clientOwnership) }
        switch notice.clientOwnership {
        case .compatibilityHook:
            await nodeServerWillStop(generationID: notice.generationID)
        case .nodeOwned:
            lock.withLock { stopCalls.append(notice.generationID) }
            runtime?.record("migration.generationWillStop")
            await forwarding.nodeGenerationWillStop(notice)
            runtime?.record("migration.appDependentSliceStopped")
        }
    }

    func nodeServerWillStop(generationID: UInt64) async {
        lock.withLock { stopCalls.append(generationID) }
        runtime?.record("migration.willStop")
        await forwarding.nodeServerWillStop(generationID: generationID)
        runtime?.record("migration.clientSliceStopped")
    }

    func nodePairedDevicesChanged(_ devices: [HydrangeaPairedDevice]) async {
        await forwarding.nodePairedDevicesChanged(devices)
    }

    func commitSnapshots() -> [LeaseSnapshot] { lock.withLock { commits } }
    func recordedStopCalls() -> [UInt64] { lock.withLock { stopCalls } }
    func clientCommitGenerations() -> [UInt64] { lock.withLock { clientCommits } }
    func recordedStopOwnerships() -> [HydrangeaNodeClientOwnership] {
        lock.withLock { stopOwnerships }
    }
    func sampleAtServerCommit() -> AppSliceSample? { lock.withLock { serverCommitSample } }
    func sampleAtClientCommit() -> AppSliceSample? { lock.withLock { clientCommitSample } }

    private func sampleAppSlice() async -> AppSliceSample {
        guard let appStore else {
            return AppSliceSample(
                sliceLive: false,
                durabilityState: .off,
                legacyPeerClient: false)
        }
        return await MainActor.run {
            AppSliceSample(
                sliceLive: appStore.transcriptSyncCoordinator != nil,
                durabilityState: appStore.hydrangeaDurabilityDiagnostics.state,
                legacyPeerClient: !hydrangeaStoredProperty(appStore, "peerClient").isNil)
        }
    }
}

@MainActor
final class AppNodeDurabilityRuntime: HydrangeaDurabilityRuntime, @unchecked Sendable {
    struct Snapshot: Sendable, Equatable {
        let ticks: Int
        let tickSessions: [[HydrangeaService.SessionInput]]
        let tickProjects: [[HydrangeaService.ProjectInput]]
        let tickOwnerDeviceIDs: [String?]
        let activations: Int
        let deactivations: Int
        let reconciles: [[String]]
        let observations: Int
        let headCallbacks: Int
        let headsServed: Int
        let manifestsServed: Int
        let shardsServed: Int
        let lockAppends: Int
        let maximumConcurrentProducingOperations: Int
    }

    var onHeadAdvanced: (@MainActor (HydrangeaHead) -> Void)?
    var onLockLedgerAdvanced: (@MainActor (HydrangeaHead) -> Void)?

    let tickEntered = AppNodeCounterSignal()
    let reconcileEntered = AppNodeCounterSignal()
    let observeEntered = AppNodeCounterSignal()

    private let ownerDeviceID: HydrangeaOwnerDeviceIDProvider
    private let tickGate: AppNodeSuspensionGate?
    private let observeGate: AppNodeSuspensionGate?
    private let emittedHead: HydrangeaHead?
    /// What `remoteLockAuthority` answers for every project. The default keeps the pre-Phase-3
    /// fixtures on "some other host owns this ledger"; a lock test that wants the LOCAL arbitration
    /// path (LOCKING §11's two siblings) passes nil so `AppStore.arbitrate` stops proxying.
    private let remoteLockAuthorityAnswer: String?
    private var ticks = 0
    private var tickSessions: [[HydrangeaService.SessionInput]] = []
    private var tickProjects: [[HydrangeaService.ProjectInput]] = []
    private var tickOwnerDeviceIDs: [String?] = []
    private var activations = 0
    private var deactivations = 0
    private var reconciles: [[String]] = []
    private var observations = 0
    private var headCallbacks = 0
    private var headsServed = 0
    private var manifestsServed = 0
    private var shardsServed = 0
    private var lockAppends = 0
    private var producingOperations = 0
    private var maximumConcurrentProducingOperations = 0
    private var replicationTransport: HydrangeaSyncCoordinator.PeerTransport?

    init(
        ownerDeviceID: HydrangeaOwnerDeviceIDProvider,
        tickGate: AppNodeSuspensionGate? = nil,
        observeGate: AppNodeSuspensionGate? = nil,
        emittedHead: HydrangeaHead? = nil,
        remoteLockAuthority: String? = "remote-authority"
    ) {
        self.ownerDeviceID = ownerDeviceID
        self.tickGate = tickGate
        self.observeGate = observeGate
        self.emittedHead = emittedHead
        self.remoteLockAuthorityAnswer = remoteLockAuthority
    }

    func tick(
        sessions: [HydrangeaService.SessionInput],
        projects: [HydrangeaService.ProjectInput],
        now: Date
    ) async {
        _ = now
        beginProducing()
        defer { endProducing() }
        ticks += 1
        tickSessions.append(sessions)
        tickProjects.append(projects)
        tickOwnerDeviceIDs.append(ownerDeviceID.value())
        await tickEntered.record()
        if let tickGate { await tickGate.wait() }
        if let emittedHead {
            headCallbacks += 1
            onHeadAdvanced?(emittedHead)
        }
    }

    func tickSession(_ session: HydrangeaService.SessionInput) async {
        beginProducing()
        defer { endProducing() }
        tickSessions.append([session])
    }

    func activateReplication(transport: HydrangeaSyncCoordinator.PeerTransport) {
        replicationTransport = transport
        activations += 1
    }

    func deactivateReplication() {
        replicationTransport = nil
        deactivations += 1
    }

    func reconcile(peers: [String]) async {
        reconciles.append(peers)
        await reconcileEntered.record()
        guard let replicationTransport else { return }
        for peer in peers { _ = await replicationTransport.fetchHeads(peer, nil) }
    }

    func observePeerHead(
        _ head: HydrangeaHead,
        from deviceID: String,
        candidates: [String]
    ) async {
        _ = head
        _ = deviceID
        _ = candidates
        await observeEntered.record()
        if let observeGate { await observeGate.wait() }
        observations += 1
    }

    func headsSnapshot(projectUUID: UUID?) async -> [HydrangeaHead] {
        _ = projectUUID
        headsServed += 1
        return emittedHead.map { [$0] } ?? []
    }

    func manifestBlob(id: String, projectUUID: UUID) async -> Data? {
        _ = id
        _ = projectUUID
        manifestsServed += 1
        return Data("app-node-manifest".utf8)
    }

    func shardBlob(id: String, projectUUID: UUID) async -> Data? {
        _ = id
        _ = projectUUID
        shardsServed += 1
        return Data("app-node-shard".utf8)
    }

    func appendLockEvent(
        _ record: HydrangeaLockLedgerRecord,
        project: HydrangeaService.ProjectInput,
        sessionDeviceID: String?
    ) async {
        _ = record
        _ = project
        _ = sessionDeviceID
        beginProducing()
        defer { endProducing() }
        lockAppends += 1
        if let emittedHead { onLockLedgerAdvanced?(emittedHead) }
    }

    func remoteLockAuthority(projectUUID: UUID, localDeviceID: String?) async -> String? {
        _ = projectUUID
        _ = localDeviceID
        return remoteLockAuthorityAnswer
    }

    func lockFenceSatisfied(
        _ heads: [HydrangeaHead],
        projectRoots: [UUID: String]
    ) async -> Bool {
        _ = heads
        _ = projectRoots
        return true
    }

    func produceSessionHistoryNow(
        _ session: HydrangeaService.SessionInput
    ) async -> HydrangeaHead? {
        _ = session
        beginProducing()
        defer { endProducing() }
        return emittedHead
    }

    func produceBaseHistoryNow(
        _ project: HydrangeaService.ProjectInput,
        branch: String?
    ) async -> HydrangeaHead? {
        _ = project
        _ = branch
        beginProducing()
        defer { endProducing() }
        return emittedHead
    }

    func lockFold(projectUUID: UUID) async -> HydrangeaLockFold? {
        _ = projectUUID
        return nil
    }

    func storeSnapshot(peers: [String]) async -> HydrangeaStoreSnapshot {
        HydrangeaStoreSnapshot(
            projects: [],
            blocked: [],
            peers: peers.map {
                HydrangeaStoreSnapshot.PeerHoldings(
                    deviceID: $0, reported: false, caughtUp: 0, behind: 0)
            })
    }

    func snapshot() -> Snapshot {
        Snapshot(
            ticks: ticks,
            tickSessions: tickSessions,
            tickProjects: tickProjects,
            tickOwnerDeviceIDs: tickOwnerDeviceIDs,
            activations: activations,
            deactivations: deactivations,
            reconciles: reconciles,
            observations: observations,
            headCallbacks: headCallbacks,
            headsServed: headsServed,
            manifestsServed: manifestsServed,
            shardsServed: shardsServed,
            lockAppends: lockAppends,
            maximumConcurrentProducingOperations: maximumConcurrentProducingOperations)
    }

    private func beginProducing() {
        producingOperations += 1
        maximumConcurrentProducingOperations = max(
            maximumConcurrentProducingOperations, producingOperations)
    }

    private func endProducing() { producingOperations -= 1 }
}

final class AppHydrangeaNodeRuntime: @unchecked Sendable {
    struct Snapshot: Sendable {
        let identityLoads: Int
        let storeCreations: Int
        let hostCreations: Int
        let hostStarts: Int
        let hostStops: Int
        let clientSliceWasStoppedBeforeHost: Bool?
        let events: [String]
    }

    let identity = DeviceIdentity()
    let replacementIdentity = DeviceIdentity()
    let pairedStore = InMemoryPairedDeviceStore()
    let lanListener: AppLifecycleListener
    let clock = AppNodeClockProbe()

    private let durabilityTickGate: AppNodeSuspensionGate?
    private let durabilityObserveGate: AppNodeSuspensionGate?
    private let durabilityEmittedHead: HydrangeaHead?
    private let durabilityRemoteLockAuthority: String?

    private let lock = NSLock()
    private var identityLoads = 0
    private var storeCreations = 0
    private var hostCreations = 0
    private var hostStarts = 0
    private var hostStops = 0
    private var clientSliceWasStoppedBeforeHost: Bool?
    private var events: [String] = []
    private var host: SyncHost?
    private var bridge: HydrangeaServerBridgeAdapter?
    private var bridges: [HydrangeaServerBridgeAdapter] = []
    private var probe: AppStoreMigrationHookProbe?
    private var clientRuntimes: [AppNodePeerClientRuntime] = []
    private var discoveries: [AppNodeLANDiscoveryRuntime] = []
    private var pathMonitors: [AppNodePathMonitorRuntime] = []
    private var durabilityRuntime: AppNodeDurabilityRuntime?
    private var durabilityFactoryMakes = 0
    private var identityWasReset = false

    init(
        durabilityTickGate: AppNodeSuspensionGate? = nil,
        durabilityObserveGate: AppNodeSuspensionGate? = nil,
        durabilityEmittedHead: HydrangeaHead? = nil,
        durabilityRemoteLockAuthority: String? = "remote-authority",
        lanSucceeds: Bool = false
    ) {
        self.durabilityTickGate = durabilityTickGate
        self.durabilityObserveGate = durabilityObserveGate
        self.durabilityEmittedHead = durabilityEmittedHead
        self.durabilityRemoteLockAuthority = durabilityRemoteLockAuthority
        self.lanListener = AppLifecycleListener(
            mode: lanSucceeds ? .succeeds : .fails("port unavailable"))
    }

    @MainActor
    func replaceDependencies(
        appStore: AppStore,
        live: HydrangeaNodeServerDependencies
    ) -> HydrangeaNodeServerDependencies {
        let probe = AppStoreMigrationHookProbe(
            forwarding: live.migrationHook,
            runtime: self,
            appStore: appStore)
        lock.withLock { self.probe = probe }

        var dependencies = live
        dependencies.identityLoader = HydrangeaNodeIdentityLoader(
            load: { [self] in
                lock.withLock {
                    identityLoads += 1
                    return identityWasReset ? replacementIdentity : identity
                }
            },
            reset: { [self] in lock.withLock { identityWasReset = true } })
        dependencies.pairedStoreFactory = HydrangeaPairedStoreFactory(
            makeStore: { [self] _ in
                lock.withLock { storeCreations += 1 }
                return pairedStore
            },
            resetStore: { _, _ in })
        dependencies.listenerFactory = HydrangeaListenerFactory(
            makeLANListener: { [lanListener] _ in
                HydrangeaLANListenerCandidate(
                    listener: lanListener,
                    assignedPort: { nil },
                    localHost: { nil })
            },
            makeComposite: live.listenerFactory.makeComposite)

        let liveHostFactory = live.hostFactory
        dependencies.hostFactory = HydrangeaHostFactory(
            makeHost: { [self] identity, bridge, store, pushRelay, direct, membership in
                let made = liveHostFactory.makeHost(
                    identity, bridge, store, pushRelay, direct, membership)
                lock.withLock {
                    hostCreations += 1
                    host = made
                    self.bridge = bridge as? HydrangeaServerBridgeAdapter
                    if let bridge = bridge as? HydrangeaServerBridgeAdapter {
                        bridges.append(bridge)
                    }
                }
                return made
            },
            startHost: { [self] host, listener in
                lock.withLock {
                    hostStarts += 1
                    events.append("host.start")
                }
                try await liveHostFactory.startHost(host, listener)
            },
            stopHost: { [self, weak appStore] host in
                let clientStopped = await MainActor.run {
                    appStore?.transcriptSyncCoordinator == nil
                }
                lock.withLock {
                    hostStops += 1
                    clientSliceWasStoppedBeforeHost = clientStopped
                    events.append("host.stop")
                }
                await liveHostFactory.stopHost(host)
            })
        dependencies.clock = HydrangeaNodeClock(
            now: { Date(timeIntervalSince1970: 1_704_164_645) },
            sleep: { [clock] duration in try await clock.sleep(duration) })
        dependencies.migrationHook = probe

        let durability = AppNodeDurabilityRuntime(
            ownerDeviceID: dependencies.ownerDeviceIDProvider,
            tickGate: durabilityTickGate,
            observeGate: durabilityObserveGate,
            emittedHead: durabilityEmittedHead,
            remoteLockAuthority: durabilityRemoteLockAuthority)
        lock.withLock { durabilityRuntime = durability }
        dependencies.durabilityRuntimeFactory = HydrangeaDurabilityRuntimeFactory {
            [self, durability] _, _, _ in
            lock.withLock { durabilityFactoryMakes += 1 }
            return durability
        }

        // The node-owned client slice. Under `.legacy`/`.server` the node's ownership is
        // `.compatibilityHook`, so none of these factories is ever invoked — which is itself an
        // assertion those checkpoints can make (`clientRuntimeCount() == 0`).
        let record: @Sendable (String) -> Void = { [weak self] event in self?.record(event) }
        let waiterCounts: @Sendable () async -> (Int, Int) = { [weak appStore] in
            await MainActor.run {
                (appStore?.chatStartedWaiters.count ?? 0,
                 appStore?.projectCreatedWaiters.count ?? 0)
            }
        }
        var clientDependencies = dependencies.clientDependencies
        clientDependencies.peerRuntimeFactory = HydrangeaPeerRuntimeFactory {
            [self] generationID, _, store, discovery, _ in
            let runtime = AppNodePeerClientRuntime(
                generationID: generationID,
                store: store,
                discoveryWasProvided: discovery != nil,
                waiterCounts: waiterCounts,
                record: record)
            lock.withLock { clientRuntimes.append(runtime) }
            return runtime
        }
        clientDependencies.discoveryFactory = HydrangeaLANDiscoveryFactory { [self] generationID in
            let discovery = AppNodeLANDiscoveryRuntime(
                generationID: generationID,
                record: record)
            lock.withLock { discoveries.append(discovery) }
            return discovery
        }
        clientDependencies.pathMonitorFactory = HydrangeaPathMonitorFactory {
            [self] generationID, onChange in
            let monitor = AppNodePathMonitorRuntime(
                generationID: generationID,
                onChange: onChange,
                record: record)
            lock.withLock { pathMonitors.append(monitor) }
            return monitor
        }
        dependencies.clientDependencies = clientDependencies
        return dependencies
    }

    func requestInboundPairing(deviceID: String, label: String) async -> Bool {
        let bridge = lock.withLock { self.bridge }
        return await bridge?.approveMacPairing(deviceID: deviceID, label: label) ?? false
    }

    func leaseMatches(_ lease: HydrangeaNodeServerLease) -> (Bool, Bool) {
        lock.withLock {
            (
                host.map { lease.host === $0 } ?? false,
                (lease.store as? InMemoryPairedDeviceStore) === pairedStore
            )
        }
    }

    func record(_ event: String) { lock.withLock { events.append(event) } }

    func snapshot() -> Snapshot {
        lock.withLock {
            Snapshot(
                identityLoads: identityLoads,
                storeCreations: storeCreations,
                hostCreations: hostCreations,
                hostStarts: hostStarts,
                hostStops: hostStops,
                clientSliceWasStoppedBeforeHost: clientSliceWasStoppedBeforeHost,
                events: events)
        }
    }

    func commitSnapshots() -> [AppStoreMigrationHookProbe.LeaseSnapshot] {
        lock.withLock { probe }?.commitSnapshots() ?? []
    }

    func recordedStopCalls() -> [UInt64] {
        lock.withLock { probe }?.recordedStopCalls() ?? []
    }

    // MARK: Node-owned client slice

    /// How many node client runtimes were constructed. Zero under `.legacy`/`.server`.
    func clientRuntimeCount() -> Int { lock.withLock { clientRuntimes.count } }
    func discoveryCount() -> Int { lock.withLock { discoveries.count } }
    func pathMonitorCount() -> Int { lock.withLock { pathMonitors.count } }

    /// The node client runtime for `generation` (1-based), or nil when it was never built.
    func clientRuntime(generation: Int = 1) -> AppNodePeerClientRuntime? {
        lock.withLock { clientRuntimes.count >= generation ? clientRuntimes[generation - 1] : nil }
    }

    func pathMonitor(generation: Int = 1) -> AppNodePathMonitorRuntime? {
        lock.withLock { pathMonitors.count >= generation ? pathMonitors[generation - 1] : nil }
    }

    func clientCommitGenerations() -> [UInt64] {
        lock.withLock { probe }?.clientCommitGenerations() ?? []
    }

    func recordedStopOwnerships() -> [HydrangeaNodeClientOwnership] {
        lock.withLock { probe }?.recordedStopOwnerships() ?? []
    }

    func sampleAtServerCommit() -> AppStoreMigrationHookProbe.AppSliceSample? {
        lock.withLock { probe }?.sampleAtServerCommit()
    }

    func sampleAtClientCommit() -> AppStoreMigrationHookProbe.AppSliceSample? {
        lock.withLock { probe }?.sampleAtClientCommit()
    }

    func durability() -> AppNodeDurabilityRuntime? { lock.withLock { durabilityRuntime } }
    func durabilityFactoryCount() -> Int { lock.withLock { durabilityFactoryMakes } }
    func nodeBroadcastCount(generation: Int? = nil) -> Int {
        let selected = lock.withLock { () -> HydrangeaServerBridgeAdapter? in
            guard let generation else { return bridge }
            return bridges.count >= generation ? bridges[generation - 1] : nil
        }
        return selected?.recordedNodeBroadcastCount() ?? 0
    }

    func serverBridge(generation: Int = 1) -> HydrangeaServerBridgeAdapter? {
        lock.withLock { bridges.count >= generation ? bridges[generation - 1] : nil }
    }
}

// MARK: - Node-owned client fakes

/// One command the node's client runtime was asked to send, together with the size of the
/// **AppStore's** waiter maps at that instant. Under `.client` both must be zero: the node
/// installs its own correlation waiter before it sends, so the app keeps no waiter map at all.
struct AppNodeSentCommand: Sendable, Equatable {
    enum Kind: Sendable, Equatable {
        case chat(requestID: String?)
        case project(requestID: String?)
        case listSessions
        case listDashboard
        case other
    }

    let kind: Kind
    let deviceID: String
    let chatWaitersAtSend: Int
    let projectWaitersAtSend: Int
}

enum AppNodeClientHandler: String, CaseIterable, Hashable, Sendable {
    case meshRoster
    case runnerPoolCredential
    case credentials
    case intelligence
    case cast
    case revert
    case chatStarted
    case projectCreated
}

final class AppNodeTransferChannel: TransferChannel, @unchecked Sendable {
    let sendEntered = AppNodeCounterSignal()
    private let sendGate: AppNodeSuspensionGate?
    private let stream: AsyncStream<TransferReply>
    private let continuation: AsyncStream<TransferReply>.Continuation
    private let lock = NSLock()
    private var sends = 0

    init(sendGate: AppNodeSuspensionGate? = nil) {
        self.sendGate = sendGate
        (stream, continuation) = AsyncStream.makeStream()
    }

    func send(_ msg: ClientMsg) async {
        _ = msg
        lock.withLock { sends += 1 }
        await sendEntered.record()
        if let sendGate { await sendGate.wait() }
        continuation.yield(.disconnected("test transfer suspended"))
    }

    func replies() -> AsyncStream<TransferReply> { stream }
    func sendCount() -> Int { lock.withLock { sends } }
}

/// The app-level stand-in for the node's `PeerClient`. It records handler installation, start /
/// stop, publication, presence emission and every sent command, and can answer a dispatch
/// synchronously so the matrix never waits on a real ack timeout.
final class AppNodePeerClientRuntime: HydrangeaPeerClientRuntime, @unchecked Sendable {
    struct Snapshot: Sendable {
        let generationID: UInt64
        let discoveryWasProvided: Bool
        let installedHandlers: Set<AppNodeClientHandler>
        let handlersAtStart: Set<AppNodeClientHandler>
        let startCalls: Int
        let stopCalls: Int
        let presenceEmissions: Int
        let reconcileCalls: Int
        let pairAttempts: Int
        let rosterPushes: Int
        let headObserverInstalls: Int
        let headFetchCalls: Int
        let lockAcquireCalls: Int
        let transferCapabilityCalls: Int
        let transferOpenCalls: Int
        let transferCloseCalls: Int
        let localAddressUpdates: Int
        let sentCommands: [AppNodeSentCommand]
    }

    let generationID: UInt64

    private let store: any PairedDeviceStore
    private let discoveryWasProvided: Bool
    private let waiterCounts: @Sendable () async -> (Int, Int)
    private let record: @Sendable (String) -> Void
    private let lock = NSLock()
    private let presenceStream: AsyncStream<[PeerClient.PeerPresence]>
    private let presenceContinuation: AsyncStream<[PeerClient.PeerPresence]>.Continuation

    private var installedHandlers: Set<AppNodeClientHandler> = []
    private var handlersAtStart: Set<AppNodeClientHandler> = []
    private var startCalls = 0
    private var stopCalls = 0
    private var presenceEmissions = 0
    private var reconcileCalls = 0
    private var pairAttempts = 0
    private var rosterPushes = 0
    private var headObserverInstalls = 0
    private var headFetchCalls = 0
    private var lockAcquireCalls = 0
    private var transferCapabilityCalls = 0
    private var transferOpenCalls = 0
    private var transferCloseCalls = 0
    private var localAddressUpdates = 0
    private var sentCommands: [AppNodeSentCommand] = []
    private var chatStartedHandler: (@Sendable (WireChatStarted, String) async -> Void)?
    private var projectCreatedHandler: (@Sendable (WireProjectCreated, String) async -> Void)?
    private var pairingDevice: PairedDevice?
    private var chatReply: ((String) -> WireChatStarted)?
    private var projectReply: ((String?) -> WireProjectCreated)?
    private var lastPresences: [PeerClient.PeerPresence] = []
    private var stopFinishesStream = true
    private var headObserver: (@Sendable (HydrangeaHead, String) async -> Void)?
    private var headFetchGate: AppNodeSuspensionGate?
    private var stagedLockOutcome: HydrangeaLockDecisionMsg.Outcome?
    private var stagedTransferChannel: (any TransferChannel)?
    private var transferOpenGate: AppNodeSuspensionGate?
    let headFetchEntered = AppNodeCounterSignal()

    init(
        generationID: UInt64,
        store: any PairedDeviceStore,
        discoveryWasProvided: Bool,
        waiterCounts: @escaping @Sendable () async -> (Int, Int),
        record: @escaping @Sendable (String) -> Void
    ) {
        let channel = AsyncStream<[PeerClient.PeerPresence]>.makeStream()
        self.generationID = generationID
        self.store = store
        self.discoveryWasProvided = discoveryWasProvided
        self.waiterCounts = waiterCounts
        self.record = record
        self.presenceStream = channel.stream
        self.presenceContinuation = channel.continuation
    }

    // MARK: Test control

    /// The device an outbound `pair(with:)` should pin and return.
    func stagePairing(_ device: PairedDevice) { lock.withLock { pairingDevice = device } }

    /// Answer a `.startChat` synchronously, inside `sendCommand`, through the node's own
    /// `chatStarted` handler — the node's waiter is already installed by then.
    func autoAnswerChat(_ make: @escaping (String) -> WireChatStarted) {
        lock.withLock { chatReply = make }
    }

    func autoAnswerProjectCreated(_ make: @escaping (String?) -> WireProjectCreated) {
        lock.withLock { projectReply = make }
    }

    func emitPresence(_ presences: [PeerClient.PeerPresence]) {
        lock.withLock {
            presenceEmissions += 1
            lastPresences = presences
        }
        presenceContinuation.yield(presences)
    }

    /// Gate A: a retired generation's transport can still be holding a presence callback when the
    /// node tears it down. Leaving the stream open models that — the *only* thing that can then
    /// stop a stale emission reaching `AppStore.meshPeers` is the node's generation guard.
    func keepPresenceStreamOpenOnStop() { lock.withLock { stopFinishesStream = false } }

    func stageHeadFetchGate(_ gate: AppNodeSuspensionGate?) {
        lock.withLock { headFetchGate = gate }
    }

    func stageLockOutcome(_ outcome: HydrangeaLockDecisionMsg.Outcome?) {
        lock.withLock { stagedLockOutcome = outcome }
    }

    func stageTransfer(
        channel: (any TransferChannel)?,
        openGate: AppNodeSuspensionGate? = nil
    ) {
        lock.withLock {
            stagedTransferChannel = channel
            transferOpenGate = openGate
        }
    }

    func emitHydrangeaHead(_ head: HydrangeaHead, from deviceID: String) async {
        let observer = lock.withLock { headObserver }
        await observer?(head, deviceID)
    }

    func snapshot() -> Snapshot {
        lock.withLock {
            Snapshot(
                generationID: generationID,
                discoveryWasProvided: discoveryWasProvided,
                installedHandlers: installedHandlers,
                handlersAtStart: handlersAtStart,
                startCalls: startCalls,
                stopCalls: stopCalls,
                presenceEmissions: presenceEmissions,
                reconcileCalls: reconcileCalls,
                pairAttempts: pairAttempts,
                rosterPushes: rosterPushes,
                headObserverInstalls: headObserverInstalls,
                headFetchCalls: headFetchCalls,
                lockAcquireCalls: lockAcquireCalls,
                transferCapabilityCalls: transferCapabilityCalls,
                transferOpenCalls: transferOpenCalls,
                transferCloseCalls: transferCloseCalls,
                localAddressUpdates: localAddressUpdates,
                sentCommands: sentCommands)
        }
    }

    // MARK: Handler installation

    func setMeshRosterHandler(
        _ handler: @escaping @Sendable (MeshRosterPush, String) async -> Void
    ) async {
        _ = handler
        install(.meshRoster)
    }

    func setRunnerPoolCredentialHandler(
        _ handler: @escaping @Sendable (WireRunnerPoolCredential) async -> Void
    ) async {
        _ = handler
        install(.runnerPoolCredential)
    }

    func setCredentialHandlers(
        manifest: @escaping @Sendable () async -> CredentialManifest?,
        seal: @escaping @Sendable (WireCredentialNeed) async -> SealedCredentialEnvelope?,
        landUpdate: @escaping @Sendable (SealedCredentialEnvelope) async -> Void,
        landRevocation: @escaping @Sendable ([CredentialTombstone], String) async -> Void
    ) async {
        _ = manifest
        _ = seal
        _ = landUpdate
        _ = landRevocation
        install(.credentials)
    }

    func setIntelligenceExecutor(
        _ handler: @escaping @Sendable (WireIntelligenceRequest) async -> WireIntelligenceResult
    ) async {
        _ = handler
        install(.intelligence)
    }

    func setCastHandlers(
        cursors: @escaping @Sendable () async -> [CastCursor],
        ingest: @escaping @Sendable (PeerClient.PeerCastEvent, String) async -> Void
    ) async {
        _ = cursors
        _ = ingest
        install(.cast)
    }

    func setRevertHandler(
        _ handler: @escaping @Sendable (SessionID, UInt64, UInt64?, String) async -> Void
    ) async {
        _ = handler
        install(.revert)
    }

    func setChatStartedHandler(
        _ handler: @escaping @Sendable (WireChatStarted, String) async -> Void
    ) async {
        lock.withLock { chatStartedHandler = handler }
        install(.chatStarted)
    }

    func setProjectCreatedHandler(
        _ handler: @escaping @Sendable (WireProjectCreated, String) async -> Void
    ) async {
        lock.withLock { projectCreatedHandler = handler }
        install(.projectCreated)
    }

    // MARK: Lifecycle

    func setLocalAddresses(_ addresses: PeerAddresses?) async {
        _ = addresses
        lock.withLock { localAddressUpdates += 1 }
    }

    func start() async throws -> AsyncStream<[PeerClient.PeerPresence]> {
        lock.withLock {
            startCalls += 1
            handlersAtStart = installedHandlers
        }
        record("client.start")
        return presenceStream
    }

    func stop() async {
        let finishes = lock.withLock { () -> Bool in
            stopCalls += 1
            return stopFinishesStream
        }
        record("client.stop")
        if finishes { presenceContinuation.finish() }
    }

    func presences() async -> [PeerClient.PeerPresence] { lock.withLock { lastPresences } }

    func reconcile() async { lock.withLock { reconcileCalls += 1 } }

    func pair(with code: String) async throws -> PeerClient.PeerPresence {
        _ = code
        lock.withLock { pairAttempts += 1 }
        guard let device = lock.withLock({ pairingDevice }) else {
            throw PeerPairError.meshOffline
        }
        await store.upsert(device)
        record("client.pair")
        let presence = PeerClient.PeerPresence(
            deviceID: device.deviceID,
            label: device.label,
            kind: device.kind,
            connected: true,
            grantedScope: device.scope,
            canAcknowledgeDispatch: true)
        lock.withLock {
            lastPresences.removeAll { $0.deviceID == presence.deviceID }
            lastPresences.append(presence)
        }
        return presence
    }

    func pushRoster(_ push: MeshRosterPush) async {
        _ = push
        lock.withLock { rosterPushes += 1 }
    }

    func pushCredentialRevocation(_ tombstones: [CredentialTombstone]) async { _ = tombstones }
    func networkPathChanged() async {}

    // MARK: Requests

    func sendCommand(_ message: ClientMsg, to deviceID: String) async -> Bool {
        let counts = await waiterCounts()
        let kind: AppNodeSentCommand.Kind
        switch message {
        case .startChat(let request): kind = .chat(requestID: request.requestID)
        case .createProject(let request): kind = .project(requestID: request.requestID)
        case .listSessions: kind = .listSessions
        case .listDashboard: kind = .listDashboard
        default: kind = .other
        }
        lock.withLock {
            sentCommands.append(AppNodeSentCommand(
                kind: kind,
                deviceID: deviceID,
                chatWaitersAtSend: counts.0,
                projectWaitersAtSend: counts.1))
        }
        record("client.send")
        switch kind {
        case .chat(let requestID):
            if let requestID,
               let make = lock.withLock({ chatReply }),
               let handler = lock.withLock({ chatStartedHandler }) {
                await handler(make(requestID), deviceID)
            }
        case .project(let requestID):
            if let make = lock.withLock({ projectReply }),
               let handler = lock.withLock({ projectCreatedHandler }) {
                await handler(make(requestID), deviceID)
            }
        default:
            break
        }
        return true
    }

    func openRemoteSession(
        _ sessionID: SessionID,
        on deviceID: String,
        sinceSeq: UInt64?
    ) async -> AsyncStream<PeerClient.RemoteSessionUpdate> {
        _ = sessionID
        _ = deviceID
        _ = sinceSeq
        return AsyncStream { $0.finish() }
    }

    func closeRemoteSession() async {}

    func sendRemoteInput(
        _ input: AgentInput,
        to sessionID: SessionID,
        on deviceID: String
    ) async {
        _ = input
        _ = sessionID
        _ = deviceID
    }

    func respondRemoteApproval(
        _ id: ApprovalID,
        _ decision: Decision,
        on deviceID: String
    ) async {
        _ = id
        _ = decision
        _ = deviceID
    }

    func fetchTranscript(
        _ sessionID: SessionID,
        afterSeq: UInt64,
        from deviceID: String
    ) async -> AsyncStream<PeerClient.TranscriptFetchUpdate> {
        _ = sessionID
        _ = afterSeq
        _ = deviceID
        return AsyncStream { continuation in
            continuation.yield(.disconnected)
            continuation.finish()
        }
    }

    func openCompatibilityTransferChannel(to deviceID: String) async -> (any TransferChannel)? {
        _ = deviceID
        let (gate, channel) = lock.withLock { () -> (AppNodeSuspensionGate?, (any TransferChannel)?) in
            transferOpenCalls += 1
            return (transferOpenGate, stagedTransferChannel)
        }
        if let gate { await gate.wait() }
        return channel
    }

    func canTransfer(to deviceID: String) async -> Bool {
        _ = deviceID
        return lock.withLock {
            transferCapabilityCalls += 1
            return stagedTransferChannel != nil
        }
    }

    func closeTransferChannel(to deviceID: String) async {
        _ = deviceID
        lock.withLock { transferCloseCalls += 1 }
    }

    func setHydrangeaHeadObserver(
        _ observer: @escaping @Sendable (HydrangeaHead, String) async -> Void
    ) async {
        lock.withLock {
            headObserver = observer
            headObserverInstalls += 1
        }
    }

    func fetchHydrangeaHeads(
        projectUUID: UUID?,
        from deviceID: String
    ) async -> [HydrangeaHead]? {
        _ = projectUUID
        _ = deviceID
        let gate = lock.withLock { () -> AppNodeSuspensionGate? in
            headFetchCalls += 1
            return headFetchGate
        }
        await headFetchEntered.record()
        if let gate { await gate.wait() }
        return []
    }

    func fetchHydrangeaManifests(
        ids: [String],
        projectUUID: UUID,
        from deviceID: String
    ) async -> [String: Data] {
        _ = ids
        _ = projectUUID
        _ = deviceID
        return [:]
    }

    func fetchHydrangeaShards(
        ids: [String],
        projectUUID: UUID,
        from deviceID: String
    ) async -> [String: Data] {
        _ = ids
        _ = projectUUID
        _ = deviceID
        return [:]
    }

    func hydrangeaLockAcquire(
        projectUUID: UUID,
        domainRef: String,
        sessionID: String,
        paths: [String],
        from deviceID: String,
        onQueued: @escaping @Sendable () -> Void
    ) async -> HydrangeaLockDecisionMsg.Outcome? {
        _ = projectUUID
        _ = domainRef
        _ = sessionID
        _ = paths
        _ = deviceID
        _ = onQueued
        return lock.withLock {
            lockAcquireCalls += 1
            return stagedLockOutcome
        }
    }

    func hydrangeaLockRelease(
        projectUUID: UUID,
        domainRef: String,
        sessionID: String,
        paths: [String]?,
        requiredHeads: [HydrangeaHead],
        from deviceID: String
    ) async -> Bool {
        _ = projectUUID
        _ = domainRef
        _ = sessionID
        _ = paths
        _ = requiredHeads
        _ = deviceID
        return false
    }

    func refreshAfterWake(reconnectStaleTransports: Bool) async { _ = reconnectStaleTransports }

    private func install(_ handler: AppNodeClientHandler) {
        _ = lock.withLock { installedHandlers.insert(handler) }
    }
}

final class AppNodeLANDiscoveryRuntime: HydrangeaLANDiscoveryRuntime, @unchecked Sendable {
    let generationID: UInt64
    private let record: @Sendable (String) -> Void
    private let lock = NSLock()
    private var startCalls = 0
    private var stopCalls = 0

    init(generationID: UInt64, record: @escaping @Sendable (String) -> Void) {
        self.generationID = generationID
        self.record = record
    }

    func start() async {
        lock.withLock { startCalls += 1 }
        record("discovery.start")
    }

    func stop() async {
        lock.withLock { stopCalls += 1 }
        record("discovery.stop")
    }

    func endpoint(forFingerprint fingerprint: String) async -> PeerEndpoint? {
        _ = fingerprint
        return nil
    }

    func counts() -> (starts: Int, stops: Int) { lock.withLock { (startCalls, stopCalls) } }
}

final class AppNodePathMonitorRuntime: HydrangeaPathMonitorRuntime, @unchecked Sendable {
    let generationID: UInt64
    private let onChange: @Sendable () -> Void
    private let record: @Sendable (String) -> Void
    private let lock = NSLock()
    private var startCalls = 0
    private var stopCalls = 0

    init(
        generationID: UInt64,
        onChange: @escaping @Sendable () -> Void,
        record: @escaping @Sendable (String) -> Void
    ) {
        self.generationID = generationID
        self.onChange = onChange
        self.record = record
    }

    func start() async {
        lock.withLock { startCalls += 1 }
        record("path.start")
    }

    func stop() async {
        lock.withLock { stopCalls += 1 }
        record("path.stop")
    }

    func emitChange() { onChange() }
    func counts() -> (starts: Int, stops: Int) { lock.withLock { (startCalls, stopCalls) } }
}

/// Read a stored property the app keeps `private` (so `@testable` can't see it) through the
/// `@Observable` backing storage. `found` is reported separately from `isNil` on purpose: if the
/// macro's storage layout or the property name ever changes, the assertion fails loudly instead of
/// silently reading "nil" forever.
@MainActor
func hydrangeaStoredProperty(
    _ store: AppStore,
    _ name: String
) -> (found: Bool, isNil: Bool) {
    for child in Mirror(reflecting: store).children {
        guard let label = child.label,
              label == name || label == "_" + name || label.hasSuffix(name)
        else { continue }
        let valueMirror = Mirror(reflecting: child.value)
        let isNil = valueMirror.displayStyle == .optional && valueMirror.children.isEmpty
        return (true, isNil)
    }
    return (false, true)
}

/// How many elements a stored collection on `store` currently holds, or nil when no such property
/// exists. The Phase 3 lock matrix needs this for `remoteLockSessions`, which is `private` (so
/// `@testable` cannot reach it) and whose EMPTINESS is the observable difference between the two
/// routes: under `<= .client` the app's wire trio records the origin there, and under
/// `.replicationProducer` the bridge adapter never enters `AppStore` at all.
func hydrangeaStoredCount(_ store: AppStore, _ name: String) -> Int? {
    for child in Mirror(reflecting: store).children {
        guard let label = child.label,
              label == name || label == "_" + name || label.hasSuffix(name)
        else { continue }
        return Mirror(reflecting: child.value).children.count
    }
    return nil
}

func hydrangeaEventually(
    timeout: Duration = .seconds(3),
    _ predicate: @Sendable () async -> Bool
) async -> Bool {
    let deadline = ContinuousClock.now.advanced(by: timeout)
    while ContinuousClock.now < deadline {
        if await predicate() { return true }
        try? await Task.sleep(for: .milliseconds(10))
    }
    return await predicate()
}
