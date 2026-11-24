import Foundation
import HydrangeaProtocol
import Testing
import HydrangeaCore
import HydrangeaMesh
import HydrangeaTransfer
import HydrangeaTestSupport

@testable import HydrangeaNode
@testable import NucleicCore

@MainActor
struct AppStoreHydrangeaFixture {
    let repo: GitTestRepo
    let database: GRDBMetadataStore
    let store: AppStore

    /// `controlled` puts the repo under the Control base so `Project.isNucleicControlled` holds —
    /// the precondition for Orchestra fan-outs, which the Phase 3 lock matrix needs to exercise
    /// LOCKING §11 re-entrancy on the node route.
    init(
        controlled: Bool = false,
        backendFactory: AppStore.BackendFactory? = nil,
        probe: AppHydrangeaNodeRuntime? = nil
    ) async throws {
        let repo = try await GitTestRepo(controlled: controlled)
        let database = try GRDBMetadataStore(path: nil)
        let worktrees = GitWorktreeManager(now: {
            Date(timeIntervalSince1970: 1_700_000_000)
        })
        let transcriptsDir = URL(fileURLWithPath: (repo.container as NSString)
            .appendingPathComponent("transcripts"))
        self.repo = repo
        self.database = database
        self.store = AppStore(
            database: database,
            worktrees: worktrees,
            transcriptsDir: transcriptsDir,
            now: { Date(timeIntervalSince1970: 1_700_000_000) }
        ) { session in
            if let backendFactory { return backendFactory(session) }
            return ScriptedBackend { events, _ in
                events.emit(.runFinished(RunFinished(outcome: .completed)))
            }
        }
        // Bind this store to a probe only on purpose: the one passed in, or the installed one when
        // this test holds the override gate. The node-dependency override is one process-global
        // consulted on every construction, so a probe must serve only the stores its own test
        // created — and a test outside the gate (which cannot know whose probe is installed) must
        // never adopt it. See `AppHydrangeaNodeRuntime.installedProbe`.
        if let probe {
            probe.bind(self.store)
        } else if SerializedHydrangeaNodeOverrideTrait.GateScope.isHeld {
            AppHydrangeaNodeRuntime.installedProbe?.bind(self.store)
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

/// How long a *test-side* wait for a fixture signal tolerates before it gives up and fails.
///
/// Deliberately generous. These waits are paid only on the failing path, but the full
/// NucleicCoreTests bundle runs ~100 tests concurrently against a saturated main actor, so a
/// signal that will arrive can still take seconds of wall clock to get scheduled. A tight bound
/// here would trade a hang for a flake; 20s is far beyond any healthy arrival and still bounded.
let hydrangeaFixtureWaitTimeout: Duration = .seconds(20)

/// Poll `condition` until it holds or `timeout` expires; on expiry record a failure at the
/// caller's source location, naming what was still outstanding, and return.
///
/// Every test-side fixture wait in this file goes through here, and none of them park on a bare
/// continuation any more. They used to: `waitUntilCount` / `waitUntilSleeping` / `waitUntilReached`
/// each suspended on a `withCheckedContinuation` that only some *other* actor could resume. When
/// a fixture mis-sequenced — most often a `releaseOne` that matched no parked sleeper and returned
/// silently — nothing ever resumed the continuation and the test suspended forever. Its suite is
/// `.serialized`, so the remaining tests never started and `swift test` stopped terminating at all:
/// one timing-sensitive flake turned into a whole-bundle hang that read as an infinitely slow run.
/// A bounded wait turns that back into a single legible red test.
func hydrangeaWaitOrFail(
    timeout: Duration = hydrangeaFixtureWaitTimeout,
    fileID: String = #fileID,
    filePath: String = #filePath,
    line: Int = #line,
    column: Int = #column,
    outstanding: @Sendable () async -> String,
    until condition: @Sendable () async -> Bool
) async {
    if await hydrangeaEventually(timeout: timeout, condition) { return }
    Issue.record(
        "fixture wait timed out after \(timeout) — \(await outstanding())",
        sourceLocation: SourceLocation(
            fileID: fileID, filePath: filePath, line: line, column: column))
}

actor AppNodeSuspensionGate {
    private var arrivals = 0
    private var released = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    /// Suspends the *production* caller until `release()`. This one stays a continuation on
    /// purpose: it is the gate the code under test blocks on, and the test always releases it.
    func wait() async {
        arrivals += 1
        guard !released else { return }
        await withCheckedContinuation { waiters.append($0) }
    }

    func arrivalCount() -> Int { arrivals }

    nonisolated func waitUntilReached(
        _ count: Int = 1,
        timeout: Duration = hydrangeaFixtureWaitTimeout,
        fileID: String = #fileID,
        filePath: String = #filePath,
        line: Int = #line,
        column: Int = #column
    ) async {
        await hydrangeaWaitOrFail(
            timeout: timeout, fileID: fileID, filePath: filePath, line: line, column: column,
            outstanding: { "gate saw \(await self.arrivalCount()) of \(count) arrivals" },
            until: { await self.arrivalCount() >= count })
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

    func record() { count += 1 }

    nonisolated func waitUntilCount(
        _ expected: Int = 1,
        timeout: Duration = hydrangeaFixtureWaitTimeout,
        fileID: String = #fileID,
        filePath: String = #filePath,
        line: Int = #line,
        column: Int = #column
    ) async {
        await hydrangeaWaitOrFail(
            timeout: timeout, fileID: fileID, filePath: filePath, line: line, column: column,
            outstanding: { "signal recorded \(await self.value()) of \(expected)" },
            until: { await self.value() >= expected })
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

    func sleep(_ duration: Duration) async throws {
        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                started += 1
                sleepers[id] = Sleeper(duration: duration, continuation: continuation)
            }
        } onCancel: {
            Task { await self.cancel(id) }
        }
    }

    nonisolated func waitUntilSleeping(
        _ count: Int = 1,
        timeout: Duration = hydrangeaFixtureWaitTimeout,
        fileID: String = #fileID,
        filePath: String = #filePath,
        line: Int = #line,
        column: Int = #column
    ) async {
        await hydrangeaWaitOrFail(
            timeout: timeout, fileID: fileID, filePath: filePath, line: line, column: column,
            outstanding: { "clock started \(await self.snapshot().started) of \(count) sleeps" },
            until: { await self.snapshot().started >= count })
    }

    /// Resume one sleeper parked on exactly `duration`.
    ///
    /// Reports when there is none, rather than returning silently. A no-op here is never benign:
    /// the caller is about to wait on whatever that sleeper was supposed to produce, so a silent
    /// miss shows up much later as an unexplained timeout — or, before the waits were bounded, as
    /// a permanent park. Naming the durations actually outstanding points straight at the
    /// mis-sequencing.
    func releaseOne(
        duration: Duration,
        fileID: String = #fileID,
        filePath: String = #filePath,
        line: Int = #line,
        column: Int = #column
    ) {
        guard let (id, sleeper) = sleepers.first(where: { $0.value.duration == duration })
        else {
            Issue.record(
                """
                no sleeper is parked on \(duration), so nothing was released \
                (outstanding: \(sleepers.values.map { "\($0.duration)" }.sorted()), \
                started: \(started), completed: \(completed), cancelled: \(cancelled))
                """,
                sourceLocation: SourceLocation(
                    fileID: fileID, filePath: filePath, line: line, column: column))
            return
        }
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

@MainActor
final class AppNodeDurabilityRuntime: HydrangeaDurabilityRuntime, @unchecked Sendable {
    /// One `retireSession` an archive/delete path drove through the node facade.
    struct RetireCall: Sendable, Equatable {
        let sessionID: String
        let repoPath: String
    }

    struct GarbageCollectionCall: Sendable, Equatable {
        let projectUUID: UUID
        let mode: HydrangeaGCMode
        let now: Date
    }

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
    var advertisementDidChange:
        (@Sendable (HydrangeaStorageAdvertisement) async -> Void)?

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
    private var retires: [RetireCall] = []
    private var garbageCollections: [GarbageCollectionCall] = []
    private var activations = 0
    private var deactivations = 0
    private var reconciles: [[String]] = []
    private var observations = 0
    private var headCallbacks = 0
    private var headsServed = 0
    private var manifestsServed = 0
    private var shardsServed = 0
    private var lockAppends = 0
    private var stagedLockFolds: [UUID: HydrangeaLockFold] = [:]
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

    func stageLockFold(_ fold: HydrangeaLockFold, projectUUID: UUID) {
        stagedLockFolds[projectUUID] = fold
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

    // MARK: Optimized-storage seams
    //
    // The lifecycle fixtures exercise production, replication and lock folding; none of them
    // observes storage policy, placement or back-fill. These are recorded rather than acted on so
    // a lifecycle assertion can never accidentally depend on eviction behaviour, which
    // `NucleicHydrangeaTests` owns.
    //
    // `locallyEvictedProjects` is the exception that must answer rather than default. Snapshot
    // capture is now admission-gated on it, and the protocol default is `nil` — "the eviction
    // history is unreadable" — which sends the producer down its fail-closed arm: it asks
    // `knownStoreProjects()` instead, and this double holds no store, so every session looks
    // evicted and every tick batch comes back empty. This fixture never evicts anything, so the
    // truthful answer is the empty set, and capture admits the sessions the lifecycle assertions
    // are actually about.
    func locallyEvictedProjects() async -> Set<UUID>? { [] }

    /// The §7.3.1 capture predicate, required rather than defaulted for the same fail-open reason
    /// `locallyEvictedProjects` must answer here: this fixture evicts nothing, so the truthful
    /// answer is `.admitted` and the lifecycle assertions keep seeing the sessions they are about.
    func captureAdmission(projectUUID: UUID) async -> HydrangeaCaptureAdmission {
        _ = projectUUID
        return .admitted
    }

    private var policyUpdates: [HydrangeaDurabilityPolicy] = []
    private var placementRosters: [HydrangeaPlacementRosterSnapshot] = []
    private var peerConnectionUpdates: [[String: Bool]] = []
    private let lifecycleStoragePolicy = HydrangeaStoragePolicy(selfDeviceID: "app-node-test")

    func updatePolicy(_ policy: HydrangeaDurabilityPolicy) async {
        policyUpdates.append(policy)
    }

    func replacePlacementRoster(_ roster: HydrangeaPlacementRosterSnapshot) async {
        placementRosters.append(roster)
    }

    func currentStorageAdvertisement() async -> HydrangeaStorageAdvertisement? { nil }

    func storagePolicy() async -> HydrangeaStoragePolicy { lifecycleStoragePolicy }

    func updatePeerConnections(_ connections: [String: Bool]) async {
        peerConnectionUpdates.append(connections)
    }

    func recordedPolicyUpdates() -> [HydrangeaDurabilityPolicy] { policyUpdates }
    func recordedPlacementRosters() -> [HydrangeaPlacementRosterSnapshot] { placementRosters }
    func recordedPeerConnectionUpdates() -> [[String: Bool]] { peerConnectionUpdates }

    func fetchCopies(
        projectUUID: UUID, candidates: [String],
        progress: @escaping @Sendable (HydrangeaBackfillProgress) -> Void
    ) async throws -> HydrangeaFetchOutcome {
        _ = projectUUID
        _ = candidates
        _ = progress
        return .current
    }

    func restoreWorktree(
        projectRepoPath: String, projectUUID: UUID, sessionID: String,
        at worktreePath: String, manifestID: String?, candidates: [String],
        progress: @escaping @Sendable (HydrangeaBackfillProgress) -> Void
    ) async throws -> HydrangeaRestoreOutcome {
        _ = projectRepoPath
        _ = projectUUID
        _ = sessionID
        _ = worktreePath
        _ = manifestID
        _ = candidates
        _ = progress
        return .nothingToRestore
    }

    func retireSession(_ sessionID: String, repoPath: String) async {
        beginProducing()
        defer { endProducing() }
        retires.append(RetireCall(sessionID: sessionID, repoPath: repoPath))
    }

    /// Read separately from `snapshot()` so the `Snapshot` struct — and every existing
    /// assertion that builds one — stays exactly as it was.
    func retireCalls() -> [RetireCall] { retires }

    func collectGarbage(
        projectUUID: UUID,
        mode: HydrangeaGCMode,
        now: Date,
        fullModePolicy: HydrangeaGCFullModePolicy?
    ) async -> HydrangeaGCProjectReport {
        beginProducing()
        defer { endProducing() }
        garbageCollections.append(.init(projectUUID: projectUUID, mode: mode, now: now))
        return HydrangeaGCProjectReport(
            projectUUID: projectUUID,
            mode: mode,
            outcome: mode == .reportOnly ? .reportOnly : .completed,
            startedAt: now,
            completedAt: now)
    }

    func garbageCollectionCalls() -> [GarbageCollectionCall] { garbageCollections }

    /// Project directories the shard store holds, and their eviction — the seam the manual
    /// reclamation pass uses to reach a *deleted* project's store, which no inventory-driven
    /// collector can see (the inventory is built from projects the app still knows about).
    var storeProjects: [UUID] = []
    private var evictedStoreProjects: [UUID] = []

    func knownStoreProjects() async -> [UUID] { storeProjects }

    func evictStoreProject(_ projectUUID: UUID) async {
        beginProducing()
        defer { endProducing() }
        storeProjects.removeAll { $0 == projectUUID }
        evictedStoreProjects.append(projectUUID)
    }

    func storeEvictionCalls() -> [UUID] { evictedStoreProjects }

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
        stagedLockFolds[projectUUID]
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

/// A weakly-held `AppStore`, so a probe's binding list neither keeps a finished test's store alive
/// nor lets a recycled `ObjectIdentifier` make a new store look bound.
struct WeakAppStoreRef {
    weak var store: AppStore?
}

final class AppHydrangeaNodeRuntime: @unchecked Sendable {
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
    private var clientSliceWasStoppedBeforeHost: Bool?
    private var host: SyncHost?
    private var bridge: HydrangeaServerBridgeAdapter?
    private var bridges: [HydrangeaServerBridgeAdapter] = []
    private var clientRuntimes: [AppNodePeerClientRuntime] = []
    private var durabilityRuntime: AppNodeDurabilityRuntime?
    private var durabilityFactoryMakes = 0
    private var identityWasReset = false
    private let lanSucceeds: Bool
    private var boundStores: [WeakAppStoreRef] = []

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
        self.lanSucceeds = lanSucceeds
        self.lanListener = AppLifecycleListener(
            mode: lanSucceeds ? .succeeds : .fails("port unavailable"))
    }

    // MARK: Store binding
    //
    // `AppStore.hydrangeaNodeServerDependenciesOverride` is one process-global closure consulted on
    // EVERY `hydrangeaNodeForStart`, including the ones a concurrently running, *untraited* suite
    // makes — AppStoreTests alone builds a great many stores and starts sync servers on them. While
    // a probe was installed, `replaceDependencies` rewrote those foreign stores' dependencies too
    // and, worse, overwrote its own captured `host`/`bridge`/`durability` with the foreign node's,
    // so the installing test then read a clock and a durability runtime that belonged to somebody
    // else's node. That is what left `HydrangeaDispatchConstructionTests`'s "Both scheduler timers
    // live in the node" failing in a full parallel bundle while passing alone.
    //
    // The probe therefore serves only the stores bound to it and hands every other store the live
    // dependencies untouched. Binding is by object identity through a weak reference, so a released
    // store can never be impersonated by a later allocation reusing its address.

    /// The probe whose closure currently occupies `AppStore.hydrangeaNodeServerDependenciesOverride`
    /// via `installOverride()`. `AppStoreHydrangeaFixture` consults this when it creates a store, so
    /// the fixtures a test builds while its probe is installed — and only those — get bound to it.
    /// The `.serializedHydrangeaNodeOverride` trait clears it alongside the override itself.
    @MainActor private(set) static weak var installedProbe: AppHydrangeaNodeRuntime?

    /// Install this probe as the process-wide override. Prefer this over assigning the closure by
    /// hand: a hand-rolled closure that forwards *every* store into `replaceDependencies` is exactly
    /// the unbound shape this seam exists to prevent.
    @MainActor
    func installOverride() {
        AppHydrangeaNodeRuntime.installedProbe = self
        AppStore.hydrangeaNodeServerDependenciesOverride = { [self] store, live in
            replaceDependencies(appStore: store, live: live)
        }
    }

    /// Forget the installed probe. Called by the trait when a test ends, so a probe that outlives
    /// its test cannot adopt a store some later suite creates.
    @MainActor
    static func clearInstalledProbe() { installedProbe = nil }

    /// Serve `store` from this probe. Fixtures bind themselves; a test that builds an `AppStore`
    /// directly and wants the probe applied to it calls this.
    @MainActor
    func bind(_ store: AppStore) {
        lock.withLock { boundStores.append(WeakAppStoreRef(store: store)) }
    }

    @MainActor
    func isBound(_ store: AppStore) -> Bool {
        lock.withLock { boundStores.contains { $0.store === store } }
    }

    @MainActor
    func replaceDependencies(
        appStore: AppStore,
        live: HydrangeaNodeServerDependencies
    ) -> HydrangeaNodeServerDependencies {
        // A store this probe was never bound to belongs to another suite running concurrently: hand
        // it the real dependencies and capture nothing from it.
        guard isBound(appStore) else { return live }
        var dependencies = live
        dependencies.identityLoader = HydrangeaNodeIdentityLoader(
            load: { [self] in
                lock.withLock { identityWasReset ? replacementIdentity : identity }
            },
            reset: { [self] in lock.withLock { identityWasReset = true } })
        dependencies.pairedStoreFactory = HydrangeaPairedStoreFactory(
            makeStore: { [pairedStore] _ in pairedStore },
            resetStore: { _, _ in })
        let assignedLANPort: @Sendable () -> UInt16?
        let injectedLANCandidates: (@Sendable (UInt16) -> [WireLANEndpoint])?
        if lanSucceeds {
            assignedLANPort = { 43_763 }
            injectedLANCandidates = { port in
                [WireLANEndpoint(host: "127.0.0.1", port: port)]
            }
        } else {
            assignedLANPort = { nil }
            injectedLANCandidates = nil
        }
        dependencies.listenerFactory = HydrangeaListenerFactory(
            makeLANListener: { [lanListener, assignedLANPort, injectedLANCandidates] _ in
                HydrangeaLANListenerCandidate(
                    listener: lanListener,
                    assignedPort: assignedLANPort,
                    localHost: { nil },
                    injectedCandidates: injectedLANCandidates)
            },
            makeComposite: live.listenerFactory.makeComposite)

        let liveHostFactory = live.hostFactory
        dependencies.hostFactory = HydrangeaHostFactory(
            makeHost: { [self] identity, bridge, store, pushRelay, direct, membership in
                let made = liveHostFactory.makeHost(
                    identity, bridge, store, pushRelay, direct, membership)
                lock.withLock {
                    host = made
                    self.bridge = bridge as? HydrangeaServerBridgeAdapter
                    if let bridge = bridge as? HydrangeaServerBridgeAdapter {
                        bridges.append(bridge)
                    }
                }
                return made
            },
            startHost: { host, listener in
                try await liveHostFactory.startHost(host, listener)
            },
            stopHost: { [self, weak appStore] host in
                let clientStopped = await MainActor.run {
                    appStore?.transcriptSyncCoordinator == nil
                }
                lock.withLock { clientSliceWasStoppedBeforeHost = clientStopped }
                await liveHostFactory.stopHost(host)
            })
        dependencies.clock = HydrangeaNodeClock(
            now: { Date(timeIntervalSince1970: 1_704_164_645) },
            sleep: { [clock] duration in try await clock.sleep(duration) })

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

        // The node-owned client slice.
        var clientDependencies = dependencies.clientDependencies
        clientDependencies.peerRuntimeFactory = HydrangeaPeerRuntimeFactory {
            [self] generationID, _, store, discovery, _ in
            let runtime = AppNodePeerClientRuntime(
                generationID: generationID,
                store: store,
                discoveryWasProvided: discovery != nil)
            lock.withLock { clientRuntimes.append(runtime) }
            return runtime
        }
        clientDependencies.discoveryFactory = HydrangeaLANDiscoveryFactory { generationID in
            AppNodeLANDiscoveryRuntime(generationID: generationID)
        }
        clientDependencies.pathMonitorFactory = HydrangeaPathMonitorFactory {
            generationID, onChange in
            AppNodePathMonitorRuntime(generationID: generationID, onChange: onChange)
        }
        dependencies.clientDependencies = clientDependencies
        return dependencies
    }

    func requestInboundPairing(
        deviceID: String,
        label: String,
        staticPublicKey: Data = Data(repeating: 0x2a, count: 32)
    ) async -> Bool {
        let bridge = lock.withLock { self.bridge }
        return await bridge?.approveMacPairing(
            deviceID: deviceID,
            label: label,
            staticPublicKey: staticPublicKey) == .approved
    }

    /// Whether the app's client-dependent slice had already been torn down when the node stopped
    /// the host. Teardown is one ordered sequence on the single route, so this must never be
    /// `false` once a stop has run.
    func clientSliceStoppedBeforeHost() -> Bool? {
        lock.withLock { clientSliceWasStoppedBeforeHost }
    }

    // MARK: Node-owned client slice

    /// How many node client runtimes were constructed — one per committed client generation.
    func clientRuntimeCount() -> Int { lock.withLock { clientRuntimes.count } }

    /// The node client runtime for `generation` (1-based), or nil when it was never built.
    func clientRuntime(generation: Int = 1) -> AppNodePeerClientRuntime? {
        lock.withLock { clientRuntimes.count >= generation ? clientRuntimes[generation - 1] : nil }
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

/// One command the node's client runtime was asked to send.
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
    case appMessage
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
/// synchronously so a test never waits on a real ack timeout.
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
        let lockReleaseCalls: Int
        let transferCapabilityCalls: Int
        let transferOpenCalls: Int
        let transferCloseCalls: Int
        let localAddressUpdates: Int
        let sentCommands: [AppNodeSentCommand]
    }

    let generationID: UInt64

    private let store: any PairedDeviceStore
    private let discoveryWasProvided: Bool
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
    private var lockReleaseCalls = 0
    private var transferCapabilityCalls = 0
    private var transferOpenCalls = 0
    private var transferCloseCalls = 0
    private var localAddressUpdates = 0
    private var sentCommands: [AppNodeSentCommand] = []
    private var createProjectRequests: [WireCreateProjectRequest] = []
    private var chatStartedHandler: (@Sendable (WireChatStarted, String) async -> Void)?
    private var projectCreatedHandler: (@Sendable (WireProjectCreated, String) async -> Void)?
    private var appMessageHandler: (@Sendable (String, JSONValue, String) async -> Void)?
    private var pairingDevice: PairedDevice?
    private var chatReply: ((String) -> WireChatStarted)?
    private var projectReply: ((String?) -> WireProjectCreated)?
    private var lastPresences: [PeerClient.PeerPresence] = []
    private var stopFinishesStream = true
    private var headObserver: (@Sendable (HydrangeaHead, String) async -> Void)?
    private var headFetchGate: AppNodeSuspensionGate?
    private var stagedLockOutcome: HydrangeaLockDecisionMsg.Outcome?
    private var stagedLockReleaseResult = false
    private var stagedTransferChannel: (any TransferChannel)?
    private var transferOpenGate: AppNodeSuspensionGate?
    let headFetchEntered = AppNodeCounterSignal()

    init(
        generationID: UInt64,
        store: any PairedDeviceStore,
        discoveryWasProvided: Bool
    ) {
        let channel = AsyncStream<[PeerClient.PeerPresence]>.makeStream()
        self.generationID = generationID
        self.store = store
        self.discoveryWasProvided = discoveryWasProvided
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

    func stageLockReleaseResult(_ result: Bool) {
        lock.withLock { stagedLockReleaseResult = result }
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
                lockReleaseCalls: lockReleaseCalls,
                transferCapabilityCalls: transferCapabilityCalls,
                transferOpenCalls: transferOpenCalls,
                transferCloseCalls: transferCloseCalls,
                localAddressUpdates: localAddressUpdates,
                sentCommands: sentCommands)
        }
    }

    func recordedCreateProjectRequests() -> [WireCreateProjectRequest] {
        lock.withLock { createProjectRequests }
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

    func setAppMessageHandler(
        _ handler: @escaping @Sendable (String, JSONValue, String) async -> Void
    ) async {
        lock.withLock { appMessageHandler = handler }
        install(.appMessage)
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
        return presenceStream
    }

    func stop() async {
        let finishes = lock.withLock { () -> Bool in
            stopCalls += 1
            return stopFinishesStream
        }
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

    func sendCommand(_ message: ClientMsg, to deviceID: String) async -> SyncClient.SendResult {
        let kind: AppNodeSentCommand.Kind
        switch message {
        case .startChat(let request), .startChatDirect(let request):
            kind = .chat(requestID: request.requestID)
        case .createProject(let request):
            kind = .project(requestID: request.requestID)
            lock.withLock { createProjectRequests.append(request) }
        case .listSessions: kind = .listSessions
        case .listDashboard: kind = .listDashboard
        default: kind = .other
        }
        lock.withLock {
            sentCommands.append(AppNodeSentCommand(kind: kind, deviceID: deviceID))
        }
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
        return .sent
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
    ) async -> SyncClient.SendResult {
        _ = input
        _ = sessionID
        _ = deviceID
        return .sent
    }

    func respondRemoteApproval(
        _ id: ApprovalID,
        _ decision: Decision,
        on deviceID: String
    ) async -> SyncClient.SendResult {
        _ = id
        _ = decision
        _ = deviceID
        return .sent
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

    func openTransferChannel(to deviceID: String) async -> (any TransferChannel)? {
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
        return lock.withLock {
            lockReleaseCalls += 1
            return stagedLockReleaseResult
        }
    }

    func refreshAfterWake(reconnectStaleTransports: Bool) async { _ = reconnectStaleTransports }

    private func install(_ handler: AppNodeClientHandler) {
        _ = lock.withLock { installedHandlers.insert(handler) }
    }
}

/// Keeps the node's client generation off real LAN discovery. Nothing is asserted about it, so it
/// answers the protocol and records nothing.
final class AppNodeLANDiscoveryRuntime: HydrangeaLANDiscoveryRuntime, @unchecked Sendable {
    let generationID: UInt64

    init(generationID: UInt64) { self.generationID = generationID }

    func start() async {}
    func stop() async {}

    func endpoint(forFingerprint fingerprint: String) async -> PeerEndpoint? {
        _ = fingerprint
        return nil
    }
}

/// Keeps the node's client generation off a real network-path monitor, and lets a test drive a
/// path change synchronously through `emitChange()`.
final class AppNodePathMonitorRuntime: HydrangeaPathMonitorRuntime, @unchecked Sendable {
    let generationID: UInt64
    private let onChange: @Sendable () -> Void

    init(generationID: UInt64, onChange: @escaping @Sendable () -> Void) {
        self.generationID = generationID
        self.onChange = onChange
    }

    func start() async {}
    func stop() async {}

    func emitChange() { onChange() }
}

func hydrangeaEventually(
    timeout: Duration = .seconds(30),
    _ predicate: @Sendable () async -> Bool
) async -> Bool {
    let deadline = ContinuousClock.now.advanced(by: timeout)
    while ContinuousClock.now < deadline {
        if await predicate() { return true }
        try? await Task.sleep(for: .milliseconds(10))
    }
    return await predicate()
}

/// Wait, bounded, for the recording durability double to have logged at least `count` retires,
/// then hand back what it logged. Archive and delete now *order* the retire and return without
/// awaiting it (§7.4 — a pathological git must never stall the UI for the many minutes
/// `GitRunner`'s timeout permits), so "the call returned" no longer implies "the retire landed".
@MainActor
func hydrangeaRetireCalls(
    _ durability: AppNodeDurabilityRuntime,
    count: Int,
    timeout: Duration = .seconds(5)
) async -> [AppNodeDurabilityRuntime.RetireCall] {
    _ = await hydrangeaEventually(timeout: timeout) {
        await MainActor.run { durability.retireCalls().count >= count }
    }
    return durability.retireCalls()
}

/// The negative form, which can only ever be a settle: give any spuriously-ordered retire a
/// window to land, and report that none did. Kept short — it is paid on every passing run.
@MainActor
func hydrangeaNoRetireBeyond(
    _ durability: AppNodeDurabilityRuntime,
    count: Int,
    settle: Duration = .milliseconds(300)
) async -> Bool {
    let grew = await hydrangeaEventually(timeout: settle) {
        await MainActor.run { durability.retireCalls().count > count }
    }
    return !grew
}

// MARK: - Two-AppStore materialization loopback

/// Generation-aware, process-local escrow for the Mac vertical slice. Both AppStores receive the
/// same instance, so B exercises custody recovery without either fixture touching Keychain.
final class HydrangeaMaterializationTestEscrow: @unchecked Sendable {
    private struct Slot: Hashable {
        let uuid: UUID
        let generation: UInt64
    }

    private let lock = NSLock()
    private var keys: [Slot: HydrangeaCrypto.ProjectKey] = [:]

    var seam: HydrangeaDurabilityEscrowSeam {
        HydrangeaDurabilityEscrowSeam(
            prepareProjectKeyServiceMigration: nil,
            escrow: { [self] key, uuid in put(key, uuid: uuid, generation: 1) },
            recover: { [self] uuid in get(uuid: uuid, generation: 1) },
            escrowGeneration: { [self] key, uuid, generation in
                put(key, uuid: uuid, generation: generation)
            },
            recoverGeneration: { [self] uuid, generation in
                get(uuid: uuid, generation: generation)
            })
    }

    func contains(_ uuid: UUID, generation: UInt64) -> Bool {
        get(uuid: uuid, generation: generation) != nil
    }

    private func put(
        _ key: HydrangeaCrypto.ProjectKey, uuid: UUID, generation: UInt64
    ) {
        lock.withLock { keys[Slot(uuid: uuid, generation: max(generation, 1))] = key }
    }

    private func get(uuid: UUID, generation: UInt64) -> HydrangeaCrypto.ProjectKey? {
        lock.withLock { keys[Slot(uuid: uuid, generation: max(generation, 1))] }
    }
}

actor HydrangeaMaterializationCommandLog {
    private var messages: [ClientMsg] = []

    func record(_ message: ClientMsg) { messages.append(message) }

    func createRequests() -> [WireCreateProjectRequest] {
        messages.compactMap { message in
            guard case .createProject(let request) = message else { return nil }
            return request
        }
    }

    func startRequests() -> [StartChatRequest] {
        messages.compactMap { message in
            guard case .startChat(let request) = message else { return nil }
            return request
        }
    }
}

/// Receiver-side test seam for the one loopback case that must execute a real clone without
/// publishing a local path. The command log sees the safe network URL; immediately before the
/// in-process receiver gets the request, this substitutes a `file://` URL for its local bare repo.
final class HydrangeaMaterializationCloneSourceOverride: @unchecked Sendable {
    private let lock = NSLock()
    private var barePath: String?

    func install(barePath: String) { lock.withLock { self.barePath = barePath } }

    func requestForLoopback(_ request: WireCreateProjectRequest) -> WireCreateProjectRequest {
        guard request.materialize == nil, let barePath = lock.withLock({ barePath }) else {
            return request
        }
        return WireCreateProjectRequest(
            gitURL: URL(fileURLWithPath: barePath).absoluteString,
            branch: request.branch,
            name: request.name,
            requestID: request.requestID,
            materialize: nil)
    }
}

/// One side of a real Noise/CBOR/AppStore loopback. Only transport, identity, persistence location,
/// and escrow are substituted; host routing, the durability actor, capture/materialization, GRDB,
/// acknowledged start, and agent launch are production implementations.
final class HydrangeaMaterializationLoopbackEndpoint: @unchecked Sendable {
    let identity = DeviceIdentity()
    let pairedStore = InMemoryPairedDeviceStore()
    let listener = ManualListener()
    let dialer = HydrangeaMaterializationLoopbackDialer()
    let commandLog = HydrangeaMaterializationCommandLog()
    let createGate = AppNodeSuspensionGate()
    let createSentGate: AppNodeSuspensionGate?
    let startGate = AppNodeSuspensionGate()
    private let cloneSourceOverride = HydrangeaMaterializationCloneSourceOverride()
    let host: String
    let port: UInt16
    let escrow: HydrangeaMaterializationTestEscrow

    init(
        host: String, port: UInt16, escrow: HydrangeaMaterializationTestEscrow,
        pauseAfterCreateSend: Bool = false
    ) {
        self.host = host
        self.port = port
        self.escrow = escrow
        self.createSentGate = pauseAfterCreateSend ? AppNodeSuspensionGate() : nil
    }

    func injectLoopbackCloneSource(barePath: String) {
        cloneSourceOverride.install(barePath: barePath)
    }

    func install(
        in live: HydrangeaNodeServerDependencies
    ) -> HydrangeaNodeServerDependencies {
        var dependencies = live
        dependencies.identityLoader = HydrangeaNodeIdentityLoader(
            load: { [identity] in identity })
        dependencies.pairedStoreFactory = HydrangeaPairedStoreFactory(
            makeStore: { [pairedStore] _ in pairedStore },
            resetStore: { _, store in
                for device in await store.all() { await store.remove(device.deviceID) }
            })
        dependencies.pairedStoreURL = nil
        dependencies.listenerFactory = HydrangeaListenerFactory(
            makeLANListener: { [listener, host, port] _ in
                HydrangeaLANListenerCandidate(
                    listener: listener, assignedPort: { port }, localHost: { host })
            },
            makeComposite: live.listenerFactory.makeComposite)
        dependencies.hostFactory = HydrangeaHostFactory(
            makeHost: { identity, bridge, store, pushRelay, direct, membership in
                SyncHost(
                    identity: identity, bridge: bridge, store: store,
                    pushRelay: pushRelay, relayMembership: membership,
                    dedupGrace: .milliseconds(20), directPathEnabled: direct)
            },
            startHost: { host, listener in try await host.start(listener: listener) },
            stopHost: { host in await host.stop() })
        dependencies.durabilityEscrow = escrow.seam
        if createSentGate != nil {
            dependencies.clock = HydrangeaNodeClock(
                now: Date.init,
                sleep: { duration in
                    try await Task.sleep(
                        for: duration == .seconds(900) ? .milliseconds(100) : duration)
                })
        }

        var clientDependencies = dependencies.clientDependencies
        clientDependencies.peerRuntimeFactory = HydrangeaPeerRuntimeFactory {
            [dialer, commandLog, createGate, createSentGate, startGate, cloneSourceOverride]
            _, identity, store, discovery, inheritedConfig in
            var config = inheritedConfig
            config.maxReconnectDelay = .milliseconds(50)
            config.idleRecheckDelay = .milliseconds(50)
            config.directEnabled = false
            return HydrangeaMaterializationLoopbackPeerRuntime(
                client: PeerClient(
                    identity: identity, store: store, dialer: dialer,
                    config: config, discovery: discovery),
                commandLog: commandLog, createGate: createGate,
                createSentGate: createSentGate, startGate: startGate,
                cloneSourceOverride: cloneSourceOverride)
        }
        clientDependencies.discoveryFactory = HydrangeaLANDiscoveryFactory { _ in nil }
        clientDependencies.pathMonitorFactory = HydrangeaPathMonitorFactory { _, _ in nil }
        dependencies.clientDependencies = clientDependencies
        return dependencies
    }
}

final class HydrangeaMaterializationLoopbackDialer: PeerDialer, @unchecked Sendable {
    private let lock = NSLock()
    private var destination: ManualListener?
    private var enabled = true
    private var channels: [MemoryChannel] = []
    private var attempts: [PeerEndpoint] = []

    var dialed: [PeerEndpoint] { lock.withLock { attempts } }

    func connect(to listener: ManualListener) {
        lock.withLock { destination = listener }
    }

    func dial(_ endpoint: PeerEndpoint) async throws -> any FrameChannel {
        let destination = lock.withLock { () -> ManualListener? in
            attempts.append(endpoint)
            return enabled ? destination : nil
        }
        guard let destination else {
            throw PeerDialError.unreachable("materialization loopback is disconnected")
        }
        let pair = MemoryChannel.pair(transport: endpoint.transport)
        lock.withLock { channels.append(pair.client) }
        destination.push(pair.server)
        return pair.client
    }

    func disconnectAndBlock() {
        let open = lock.withLock { () -> [MemoryChannel] in
            enabled = false
            let open = channels
            channels.removeAll()
            return open
        }
        for channel in open { channel.close() }
    }

    func reconnect() { lock.withLock { enabled = true } }
}

struct HydrangeaMaterializationLoopbackPeerRuntime: HydrangeaPeerClientRuntime {
    let client: PeerClient
    let commandLog: HydrangeaMaterializationCommandLog
    let createGate: AppNodeSuspensionGate
    let createSentGate: AppNodeSuspensionGate?
    let startGate: AppNodeSuspensionGate
    let cloneSourceOverride: HydrangeaMaterializationCloneSourceOverride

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
            manifest: manifest, seal: seal, landUpdate: landUpdate,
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
        _ sessionID: SessionID, on deviceID: String, sinceSeq: UInt64?
    ) async -> AsyncStream<PeerClient.RemoteSessionUpdate> {
        await client.openRemoteSession(sessionID, on: deviceID, sinceSeq: sinceSeq)
    }
    func closeRemoteSession() async { await client.closeRemoteSession() }
    func sendRemoteInput(
        _ input: AgentInput, to sessionID: SessionID, on deviceID: String
    ) async -> SyncClient.SendResult {
        await client.sendRemoteInput(input, to: sessionID, on: deviceID)
    }
    func respondRemoteApproval(
        _ id: ApprovalID, _ decision: Decision, on deviceID: String
    ) async -> SyncClient.SendResult { await client.respondRemoteApproval(id, decision, on: deviceID) }
    func sendCommand(_ message: ClientMsg, to deviceID: String) async -> SyncClient.SendResult {
        await commandLog.record(message)
        switch message {
        case .createProject: await createGate.wait()
        case .startChat: await startGate.wait()
        default: break
        }
        let delivered: ClientMsg
        if case .createProject(let request) = message {
            delivered = .createProject(cloneSourceOverride.requestForLoopback(request))
        } else {
            delivered = message
        }
        let sent = await client.sendCommand(delivered, to: deviceID)
        if case .createProject = message { await createSentGate?.wait() }
        return sent
    }
    func fetchTranscript(
        _ sessionID: SessionID, afterSeq: UInt64, from deviceID: String
    ) async -> AsyncStream<PeerClient.TranscriptFetchUpdate> {
        await client.fetchTranscript(sessionID, afterSeq: afterSeq, from: deviceID)
    }
    func canTransfer(to deviceID: String) async -> Bool { await client.canTransfer(to: deviceID) }
    func openTransferChannel(to deviceID: String) async -> (any TransferChannel)? {
        await client.openTransferChannel(to: deviceID)
    }
    func closeTransferChannel(to deviceID: String) async {
        await client.closeTransferChannel(to: deviceID)
    }
    func setHydrangeaHeadObserver(
        _ observer: @escaping @Sendable (HydrangeaHead, String) async -> Void
    ) async { await client.setHydrangeaHeadObserver(observer) }
    func fetchHydrangeaHeads(
        projectUUID: UUID?, from deviceID: String
    ) async -> [HydrangeaHead]? {
        await client.fetchHydrangeaHeads(projectUUID: projectUUID, from: deviceID)
    }
    func fetchHydrangeaHeadsReply(
        projectUUID: UUID?, from deviceID: String
    ) async -> HydrangeaHeadsReply? {
        await client.fetchHydrangeaHeadsReply(projectUUID: projectUUID, from: deviceID)
    }
    func fetchHydrangeaManifests(
        ids: [String], projectUUID: UUID, from deviceID: String
    ) async -> [String: Data] {
        await client.fetchHydrangeaManifests(ids: ids, projectUUID: projectUUID, from: deviceID)
    }
    func fetchHydrangeaShards(
        ids: [String], projectUUID: UUID, from deviceID: String
    ) async -> [String: Data] {
        await client.fetchHydrangeaShards(ids: ids, projectUUID: projectUUID, from: deviceID)
    }
    func hydrangeaLockAcquire(
        projectUUID: UUID, domainRef: String, sessionID: String, paths: [String],
        from deviceID: String, onQueued: @escaping @Sendable () -> Void
    ) async -> HydrangeaLockDecisionMsg.Outcome? {
        await client.hydrangeaLockAcquire(
            projectUUID: projectUUID, domainRef: domainRef, sessionID: sessionID,
            paths: paths, from: deviceID, onQueued: onQueued)
    }
    func hydrangeaLockRelease(
        projectUUID: UUID, domainRef: String, sessionID: String, paths: [String]?,
        requiredHeads: [HydrangeaHead], from deviceID: String
    ) async -> Bool {
        await client.hydrangeaLockRelease(
            projectUUID: projectUUID, domainRef: domainRef, sessionID: sessionID,
            paths: paths, requiredHeads: requiredHeads, from: deviceID)
    }
    func refreshAfterWake(reconnectStaleTransports: Bool) async {
        await client.refreshAfterWake(reconnectStaleTransports: reconnectStaleTransports)
    }
}

@MainActor
func hydrangeaMaterializationService(in store: AppStore) async -> HydrangeaService? {
    guard let node = store.hydrangeaNode else { return nil }
    let runtimeBox = await node.durabilityRuntimeBox
    return await runtimeBox.withRuntime { runtime in
        await runtime.hydrangeaService
    } ?? nil
}

#if os(macOS)
/// A restartable headless runner for the slice-4 materialization vertical test. The metadata store
/// and runner vault live beneath stable, distinct `support` and `home` roots; only the AppStore and
/// vault handles are replaced at restart. `NucleicHeadless.loadPersistentState` is deliberately
/// part of every construction so the second store follows the daemon's production boot order.
@MainActor
final class PersistentHeadlessHydrangeaRunnerFixture {
    let root: URL
    let support: URL
    let home: URL

    private let sealingKeyBytes: Data
    private(set) var store: AppStore?
    private(set) var vault: RunnerCredentialVault?

    init(label: String) throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent(
            "\(label)-\(UUID().uuidString)", isDirectory: true)
        support = root.appendingPathComponent("support", isDirectory: true)
        home = root.appendingPathComponent("home", isDirectory: true)
        sealingKeyBytes = DeviceIdentity().staticKey.rawRepresentation
        try FileManager.default.createDirectory(
            at: support, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(
            at: home, withIntermediateDirectories: true)
    }

    /// Build a fresh store and vault over the same durable roots. The vault is attached before
    /// `loadPersistentState` because that call may construct the node while recovering transfers.
    @discardableResult
    func rebuild() async throws -> AppStore {
        precondition(store == nil && vault == nil)
        let freshVault = RunnerCredentialVault(
            home: home, sealingKeyBytes: sealingKeyBytes)
        let freshStore = try NucleicHeadless.makeStore(support: support)
        freshStore.runnerCredentialVault = freshVault
        freshStore.syncHostName = "Persistent cloud runner"
        freshStore.meshSelfKind = .cloud
        freshStore.meshAutoApprovePairing = true
        vault = freshVault
        store = freshStore
        await NucleicHeadless.loadPersistentState(freshStore)
        return freshStore
    }

    /// `HydrangeaMaterializationLoopbackEndpoint.install` intentionally installs the old shared
    /// test escrow. Apply the runner seam *after* it so this fixture can only recover from the
    /// current vault's owner-only file, even though the test itself is compiled on Darwin.
    func installRunnerEndpoint(
        _ endpoint: HydrangeaMaterializationLoopbackEndpoint,
        for candidate: AppStore,
        in live: HydrangeaNodeServerDependencies
    ) -> HydrangeaNodeServerDependencies {
        guard candidate === store, let vault else { return live }
        var dependencies = endpoint.install(in: live)
        dependencies.durabilityEscrow = .runner(
            recoverGeneration: vault.custodyRecoveryGeneration)
        return dependencies
    }

    func stopAndRelease() async {
        if let store { await store.stopSyncServer() }
        store = nil
        vault = nil
    }

    func cleanup() async {
        await stopAndRelease()
        try? FileManager.default.removeItem(at: root)
        NucleicPaths.resetInstalledLocations()
    }
}
#endif
