import Foundation
import HydrangeaProtocol
import HydrangeaMesh
import HydrangeaCore
import HydrangeaTransfer
import HydrangeaContinuity
@testable import HydrangeaNode

private struct NodeTestUnavailableLegacyPort: HydrangeaLegacyPersistencePort {
    func readDocument(for source: HydrangeaPersistenceSourceID) async throws -> Data? { nil }
    func replaceDocument(
        _ document: Data?, for source: HydrangeaPersistenceSourceID
    ) async throws {}
}

actor NodeTestPersistenceLegacyPort: HydrangeaLegacyPersistencePort {
    private var documents: [HydrangeaPersistenceSourceID: Data]
    private var failingReplacements: Set<HydrangeaPersistenceSourceID> = []
    private var replacementOrder: [HydrangeaPersistenceSourceID] = []

    init(documents: [HydrangeaPersistenceSourceID: Data] = [:]) {
        self.documents = documents
    }

    func readDocument(for source: HydrangeaPersistenceSourceID) async throws -> Data? {
        documents[source]
    }

    func replaceDocument(
        _ document: Data?, for source: HydrangeaPersistenceSourceID
    ) async throws {
        replacementOrder.append(source)
        guard !failingReplacements.contains(source) else {
            throw NodeTestPersistenceLegacyPortError.injectedReplacementFailure(source)
        }
        documents[source] = document
    }

    func document(for source: HydrangeaPersistenceSourceID) -> Data? {
        documents[source]
    }

    func replaceExternally(
        _ document: Data?, for source: HydrangeaPersistenceSourceID
    ) {
        documents[source] = document
    }

    func failReplacements(for source: HydrangeaPersistenceSourceID) {
        failingReplacements.insert(source)
    }

    func allowReplacements(for source: HydrangeaPersistenceSourceID) {
        failingReplacements.remove(source)
    }

    func recordedReplacementOrder() -> [HydrangeaPersistenceSourceID] {
        replacementOrder
    }
}

enum NodeTestPersistenceLegacyPortError: Error {
    case injectedReplacementFailure(HydrangeaPersistenceSourceID)
}

struct NodeTestPersistenceImportFixture {
    let root: URL
    let paths: HydrangeaPersistencePaths
    let legacyPort: NodeTestPersistenceLegacyPort
    let runtime: HydrangeaPersistenceRuntime
    let coordinator: HydrangeaPersistenceCoordinator
    let markers: HydrangeaImportMarkerStore

    func remove() {
        try? FileManager.default.removeItem(at: root)
    }
}

func makeNodeTestPersistenceImportFixture(
    documents: [HydrangeaPersistenceSourceID: Data] = [:]
) throws -> NodeTestPersistenceImportFixture {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(
        "hydrangea-document-import-\(UUID().uuidString)", isDirectory: true)
    let paths = HydrangeaPersistencePaths(
        durabilityStoreRoot: root.appendingPathComponent("carbon", isDirectory: true))
    let legacyPort = NodeTestPersistenceLegacyPort(documents: documents)
    let legacySecrets = NodeTestVerifiedSecretStore(values: [
        HostIdentityStore.account: DeviceIdentity().exportRaw(),
    ])
    let suite = "hydrangea-document-import-\(UUID().uuidString)"
    let defaults = UserDefaults(suiteName: suite)!
    let markers = HydrangeaImportMarkerStore(url: paths.importMarkers)
    let runtime = HydrangeaPersistenceRuntime(
        verifyingDefaults: HydrangeaVerifyingUserDefaults(
            defaults: defaults, domainName: suite),
        legacyPortFactory: { _ in legacyPort },
        legacySecretStore: legacySecrets,
        nodeSecretStore: NodeTestVerifiedSecretStore(),
        persistencePaths: paths,
        legacyPairedDevicesURL: root.appendingPathComponent("paired-devices.json"),
        importMarkers: markers,
        identityGenerator: { DeviceIdentity() },
        dispatchPreparation: HydrangeaPersistencePreparation(prepare: { true }),
        dispatchServingGate: HydrangeaPersistenceServingControl(
            enable: {}, disable: {}, isEnabled: { true }))
    return NodeTestPersistenceImportFixture(
        root: root,
        paths: paths,
        legacyPort: legacyPort,
        runtime: runtime,
        coordinator: HydrangeaPersistenceCoordinator(runtime: runtime),
        markers: markers)
}

extension HydrangeaPersistenceRuntime {
    static var nodeTest: HydrangeaPersistenceRuntime {
        let suite = "hydrangea-node-tests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        return HydrangeaPersistenceRuntime(
            verifyingDefaults: HydrangeaVerifyingUserDefaults(
                defaults: defaults, domainName: suite),
            legacyPortFactory: { _ in NodeTestUnavailableLegacyPort() },
            dispatchPreparation: HydrangeaPersistencePreparation(prepare: { true }),
            dispatchServingGate: HydrangeaPersistenceServingControl(
                enable: {}, disable: {}, isEnabled: { true }))
    }
}

final class NodeTestVerifiedSecretStore: VerifiedSecretStore, @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String: Data]
    private var failingReads: Set<String>
    private var failingWrites: Set<String>
    private var failingRemovals: Set<String>

    init(
        values: [String: Data] = [:],
        failingReads: Set<String> = [],
        failingWrites: Set<String> = [],
        failingRemovals: Set<String> = []
    ) {
        self.values = values
        self.failingReads = failingReads
        self.failingWrites = failingWrites
        self.failingRemovals = failingRemovals
    }

    func readSecret(service: String?, account: String) -> SecretStoreReadStatus {
        lock.lock()
        defer { lock.unlock() }
        if failingReads.contains(account) {
            return .failure(SecretStoreFailure(
                operation: .read, message: "injected read denial"))
        }
        return values[account].map(SecretStoreReadStatus.present) ?? .absent
    }

    func writeSecret(
        service: String?, account: String, data: Data
    ) -> SecretStoreMutationStatus {
        lock.lock()
        if failingWrites.contains(account) {
            lock.unlock()
            return .failure(SecretStoreFailure(
                operation: .write, message: "injected write denial"))
        }
        values[account] = data
        lock.unlock()
        return .success
    }

    func removeSecret(service: String?, account: String) -> SecretStoreMutationStatus {
        lock.lock()
        if failingRemovals.contains(account) {
            lock.unlock()
            return .failure(SecretStoreFailure(
                operation: .remove, message: "injected removal denial"))
        }
        values[account] = nil
        lock.unlock()
        return .success
    }

    func get(service: String?, account: String) -> Data? {
        guard case .present(let data) = readSecret(service: service, account: account) else {
            return nil
        }
        return data
    }

    @discardableResult
    func set(service: String?, account: String, data: Data) -> Bool {
        writeSecret(service: service, account: account, data: data) == .success
    }

    func remove(service: String?, account: String) {
        _ = removeSecret(service: service, account: account)
    }

    func stored(account: String) -> Data? {
        lock.lock()
        defer { lock.unlock() }
        return values[account]
    }

    func failWrites(for account: String) {
        lock.lock()
        failingWrites.insert(account)
        lock.unlock()
    }
}

actor InMemoryMeshDispatchStore: MeshDispatchPersisting {
    private var records: [String: MeshDispatchRecord] = [:]
    private var reads = 0
    private let readGate: NodeTestSuspensionGate?

    init(readGate: NodeTestSuspensionGate? = nil) {
        self.readGate = readGate
    }

    func enqueueMeshDispatch(_ record: MeshDispatchRecord) async throws {
        records[record.id] = record
    }

    func queuedMeshDispatches() async throws -> [MeshDispatchRecord] {
        reads += 1
        if let readGate { await readGate.wait() }
        return records.values.sorted {
            if $0.createdAt != $1.createdAt { return $0.createdAt < $1.createdAt }
            return $0.id < $1.id
        }
    }

    func removeMeshDispatch(id: String) async throws { records[id] = nil }

    func removeMeshDispatches(projectID: ProjectID) async throws {
        records = records.filter { $0.value.projectID != projectID }
    }

    func snapshot() -> [MeshDispatchRecord] {
        records.values.sorted { $0.id < $1.id }
    }

    func readCount() -> Int { reads }
}

actor FakeDispatchDelegate: HydrangeaDispatchDelegate, HydrangeaSessionDiagnosticsProviding {
    nonisolated let dispatchStore: any MeshDispatchPersisting
    private var card: RunnerPresence
    private var runResult: WireChatStarted
    private var runCalls: [(StartChatRequest, String, String)] = []
    private var createCalls: [WireCreateProjectRequest] = []
    private var materializeCalls: [(WireCreateProjectRequest, String)] = []
    private var createResult: WireProjectCreated?
    private var placementFactsValue: HydrangeaPlacementFacts
    private var placementFactsPins: [HydrangeaMaterializationPin?] = []
    private var recaptureResult: HydrangeaDispatchRecapture?
    private var recaptureCalls: [HydrangeaChatDispatch] = []
    private var sealResult: [WireHydrangeaSealedProjectKey] = []
    private var sealCalls: [(String, String)] = []
    private var candidates: [HydrangeaRebalanceCandidate]
    private var sessionDiagnosticRows: [HydrangeaSessionDiagnostic]
    private var candidateReads = 0
    private var rebalanceCalls: [(SessionID, String, Bool)] = []
    private let rebalanceGate: NodeTestSuspensionGate?

    init(
        dispatchStore: any MeshDispatchPersisting = InMemoryMeshDispatchStore(),
        runResult: WireChatStarted = WireChatStarted(
            requestID: "not-scripted", error: "not scripted"),
        card: RunnerPresence = RunnerPresence(
            hostName: "Node Test Host", kind: .mac, canRunAgents: true,
            acceptsMeshDispatch: true, activeSessionCount: 0, maxConcurrent: nil,
            backends: [], projects: [], canCreateProjects: true,
            updatedAt: Date(timeIntervalSince1970: 1_704_164_645)),
        candidates: [HydrangeaRebalanceCandidate] = [],
        sessionDiagnostics: [HydrangeaSessionDiagnostic] = [],
        rebalanceGate: NodeTestSuspensionGate? = nil,
        createResult: WireProjectCreated? = nil,
        placementFacts: HydrangeaPlacementFacts = .unobserved,
        recapture: HydrangeaDispatchRecapture? = nil
    ) {
        self.dispatchStore = dispatchStore
        self.runResult = runResult
        self.card = card
        self.candidates = candidates
        self.sessionDiagnosticRows = sessionDiagnostics
        self.rebalanceGate = rebalanceGate
        self.createResult = createResult
        self.placementFactsValue = placementFacts
        self.recaptureResult = recapture
    }

    func runDispatchedChat(
        _ request: StartChatRequest,
        requestID: String,
        from sourceDeviceID: String
    ) async -> WireChatStarted {
        runCalls.append((request, requestID, sourceDeviceID))
        return WireChatStarted(
            requestID: requestID,
            sessionID: runResult.sessionID,
            error: runResult.error)
    }

    func createProject(
        _ request: WireCreateProjectRequest
    ) async throws -> WireProjectCreated {
        createCalls.append(request)
        return WireProjectCreated(requestID: request.requestID, error: "not scripted")
    }

    func materializeProject(
        _ request: WireCreateProjectRequest,
        from sourceDeviceID: String
    ) async throws -> WireProjectCreated {
        materializeCalls.append((request, sourceDeviceID))
        guard let createResult else {
            throw WireError(code: .unsupported, message: "not scripted")
        }
        return createResult
    }

    func placementFacts(
        pin: HydrangeaMaterializationPin?
    ) async -> HydrangeaPlacementFacts {
        placementFactsPins.append(pin)
        return placementFactsValue
    }

    func recaptureForDispatch(
        _ chat: HydrangeaChatDispatch
    ) async -> HydrangeaDispatchRecapture {
        recaptureCalls.append(chat)
        return recaptureResult ?? .recaptured(chat)
    }

    func sealProjectKeys(
        for pin: HydrangeaMaterializationPin,
        to hostID: String,
        acquisitionRequestID: String
    ) async -> [WireHydrangeaSealedProjectKey] {
        sealCalls.append((hostID, acquisitionRequestID))
        return sealResult
    }

    func presenceCard() async -> RunnerPresence { card }

    func rebalanceCandidates() async -> [HydrangeaRebalanceCandidate] {
        candidateReads += 1
        if let rebalanceGate { await rebalanceGate.wait() }
        return candidates
    }

    func hydrangeaSessionDiagnosticsSnapshot() async -> [HydrangeaSessionDiagnostic] {
        sessionDiagnosticRows
    }

    func didRebalanceSession(
        _ id: SessionID,
        to hostID: String,
        ackPending: Bool
    ) async {
        rebalanceCalls.append((id, hostID, ackPending))
    }

    func setCard(_ value: RunnerPresence) { card = value }
    func setRebalanceCandidates(_ value: [HydrangeaRebalanceCandidate]) {
        candidates = value
    }

    func setRecapture(_ value: HydrangeaDispatchRecapture) { recaptureResult = value }
    func setPlacementFacts(_ value: HydrangeaPlacementFacts) { placementFactsValue = value }
    func setSealResult(_ value: [WireHydrangeaSealedProjectKey]) { sealResult = value }
    /// `(hostID, acquisitionRequestID)` for every key-sealing request, in order.
    func recordedSealCalls() -> [(String, String)] { sealCalls }

    func recordedRunCallCount() -> Int { runCalls.count }
    func recordedRunRequestIDs() -> [String] { runCalls.map(\.1) }
    /// The authenticated connection device each acknowledged start arrived with.
    func recordedRunSourceDeviceIDs() -> [String] { runCalls.map(\.2) }
    func recordedCreateCallCount() -> Int { createCalls.count + materializeCalls.count }
    func recordedCreateSourceDeviceIDs() -> [String] { materializeCalls.map(\.1) }
    func recordedMaterializeRequestIDs() -> [String?] { materializeCalls.map(\.0.requestID) }
    func recordedPlacementFactsPins() -> [HydrangeaMaterializationPin?] { placementFactsPins }
    func recordedRecaptureCount() -> Int { recaptureCalls.count }
    func recordedRebalanceCalls() -> [(SessionID, String, Bool)] { rebalanceCalls }
    func recordedRebalanceCandidateReads() -> Int { candidateReads }
}

actor NodeTestCastMigrationPort: HydrangeaNodeCastMigrationPort {
    private var seededPresence: [String: RunnerPresence]
    private var publishedPresence: [RunnerPresence] = []
    private var contexts: [HydrangeaQueuedDispatchContext]
    private var resolutions: [[HydrangeaQueuedDispatchResolution]] = []
    private var ingestedEvents = 0
    private var snapshotGate: NodeTestSuspensionGate?
    private var snapshotReads = 0
    private var reportedSQLMilliseconds: Int?

    init(
        seededPresence: [String: RunnerPresence] = [:],
        contexts: [HydrangeaQueuedDispatchContext] = []
    ) {
        self.seededPresence = seededPresence
        self.contexts = contexts
    }

    func subscriptionCursors() async -> [CastCursor] { [] }
    func runnerPresenceSnapshot() async -> [String: RunnerPresence] {
        snapshotReads += 1
        // The seed-order probe: while the gate holds the read, a test can see whether the node
        // went on to start its client runtime without the seed.
        if let snapshotGate { await snapshotGate.wait() }
        return seededPresence
    }
    /// The timed read the node's seed task calls: the same gate-parked snapshot, reporting
    /// `reportedSQLMilliseconds` as the store's own time (nil = the port cannot tell).
    func runnerPresenceSnapshotTimed() async -> HydrangeaRunnerPresenceSeedRead {
        let presence = await runnerPresenceSnapshot()
        return HydrangeaRunnerPresenceSeedRead(
            presence: presence, sqlMilliseconds: reportedSQLMilliseconds)
    }
    func reportSQLMilliseconds(_ value: Int?) { reportedSQLMilliseconds = value }
    func publishRunnerPresence(_ presence: RunnerPresence) async {
        publishedPresence.append(presence)
    }
    /// Parks every `runnerPresenceSnapshot()` on the returned gate until the test releases it.
    func holdSnapshot() -> NodeTestSuspensionGate {
        let gate = NodeTestSuspensionGate()
        snapshotGate = gate
        return gate
    }
    func snapshotReadCount() -> Int { snapshotReads }
    func queuedDispatchContexts() async -> [HydrangeaQueuedDispatchContext] { contexts }
    func didResolveQueuedDispatches(
        _ values: [HydrangeaQueuedDispatchResolution]
    ) async { resolutions.append(values) }
    func ingest(_ event: PeerClient.PeerCastEvent, from deviceID: String) async {
        _ = event
        _ = deviceID
        ingestedEvents += 1
    }

    func setContexts(_ values: [HydrangeaQueuedDispatchContext]) { contexts = values }
    func published() -> [RunnerPresence] { publishedPresence }
    func resolutionBatches() -> [[HydrangeaQueuedDispatchResolution]] { resolutions }
    func ingestCount() -> Int { ingestedEvents }
}

struct NodeTestEmptyDurabilityDataSource: HydrangeaDurabilityDataSource {
    func capturableSessions() async -> [HydrangeaService.SessionInput] { [] }
    func projectInputs() async -> [HydrangeaService.ProjectInput] { [] }
    func storageInventory() async -> HydrangeaStorageInventorySnapshot? { nil }
    func retentionInventory() async -> [HydrangeaRetentionProjectInventory] { [] }

    func lockContexts() async -> [HydrangeaLockContext] { [] }

    /// Fail-closed like a host that cannot prepare: every item comes back `.failed`, never `.clean`.
    func prepareWorktreesForLockGrant(
        _ batch: HydrangeaLockPreparationBatch
    ) async -> HydrangeaLockPreparationBatchResult {
        HydrangeaLockPreparationBatchResult(items: batch.items.map {
            HydrangeaLockPreparationBatchResult.Item(
                sessionID: $0.sessionID, outcome: .failed(reason: "no data source"))
        })
    }
}

enum NodeTestSuspension: CaseIterable, Sendable {
    case tailnetLogin
    case hostStart
    case clientHandlerInstallation
    case clientStart
    case outboundPairing
    case leaveMeshTombstone
    case identityLoad
    case hydrangeaHeadFetch

    // The pre-2b server gate intentionally ranges only over its original suspension points.
    // Client and pairing gates enumerate their own relevant cases explicitly.
    static let allCases: [NodeTestSuspension] = [.tailnetLogin, .hostStart]
}

actor NodeTestSuspensionGate {
    private var arrivals = 0
    private var released = false
    private var waiters: [CheckedContinuation<Void, Never>] = []
    private var arrivalWaiters: [(Int, CheckedContinuation<Void, Never>)] = []

    func wait() async {
        arrivals += 1
        let ready = arrivalWaiters.filter { arrivals >= $0.0 }
        arrivalWaiters.removeAll { arrivals >= $0.0 }
        for (_, continuation) in ready { continuation.resume() }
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
        for continuation in pending { continuation.resume() }
    }
}

actor NodeTestCounterSignal {
    private var count = 0
    private var waiters: [(Int, CheckedContinuation<Void, Never>)] = []

    func record() {
        count += 1
        let ready = waiters.filter { count >= $0.0 }
        waiters.removeAll { count >= $0.0 }
        for (_, continuation) in ready { continuation.resume() }
    }

    func waitUntilCount(_ expected: Int = 1) async {
        guard count < expected else { return }
        await withCheckedContinuation { waiters.append((expected, $0)) }
    }

    func value() -> Int { count }
}

actor NodeTestClockProbe {
    struct Snapshot: Sendable, Equatable {
        let started: Int
        let cancelled: Int
        let completed: Int
        let outstanding: Int
    }

    private var started = 0
    private var cancelled = 0
    private var completed = 0
    private struct Sleeper {
        let duration: Duration
        let continuation: CheckedContinuation<Void, Error>
    }
    private var sleepers: [UUID: Sleeper] = [:]
    private var arrivalWaiters: [(Int, CheckedContinuation<Void, Never>)] = []
    private var durationArrivalWaiters: [(Duration, CheckedContinuation<Void, Never>)] = []
    private var cancellationWaiters: [(Int, CheckedContinuation<Void, Never>)] = []

    func sleep(_ duration: Duration) async throws {
        _ = duration
        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                started += 1
                sleepers[id] = Sleeper(duration: duration, continuation: continuation)
                let ready = arrivalWaiters.filter { started >= $0.0 }
                arrivalWaiters.removeAll { started >= $0.0 }
                for (_, waiter) in ready { waiter.resume() }
                let durationReady = durationArrivalWaiters.filter { duration == $0.0 }
                durationArrivalWaiters.removeAll { duration == $0.0 }
                for (_, waiter) in durationReady { waiter.resume() }
            }
        } onCancel: {
            Task { await self.cancel(id) }
        }
    }

    func waitUntilSleeping(_ count: Int = 1) async {
        guard started < count else { return }
        await withCheckedContinuation { arrivalWaiters.append((count, $0)) }
    }

    func waitUntilSleeping(duration: Duration) async {
        guard !sleepers.values.contains(where: { $0.duration == duration }) else { return }
        await withCheckedContinuation { durationArrivalWaiters.append((duration, $0)) }
    }

    func waitUntilCancelled(_ count: Int = 1) async {
        guard cancelled < count else { return }
        await withCheckedContinuation { cancellationWaiters.append((count, $0)) }
    }

    func releaseOne() {
        guard let (id, sleeper) = sleepers.first else { return }
        sleepers[id] = nil
        completed += 1
        sleeper.continuation.resume()
    }

    func releaseOne(duration: Duration) {
        guard let (id, sleeper) = sleepers.first(where: { $0.value.duration == duration }) else {
            return
        }
        sleepers[id] = nil
        completed += 1
        sleeper.continuation.resume()
    }

    func releaseAll() {
        let pending = sleepers
        sleepers.removeAll()
        completed += pending.count
        for sleeper in pending.values { sleeper.continuation.resume() }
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
        let ready = cancellationWaiters.filter { cancelled >= $0.0 }
        cancellationWaiters.removeAll { cancelled >= $0.0 }
        for (_, waiter) in ready { waiter.resume() }
    }
}

private struct NodeTestFailure: LocalizedError, Sendable {
    let message: String
    var errorDescription: String? { message }
}

extension HydrangeaDurabilityRuntimeFactory {
    /// Fails construction so `startDurabilityProducerIfNeeded()` bails before it starts the
    /// producer's periodic tick. Suites that model a different seam with a clock probe use this
    /// to keep that tick off the probe.
    static let nodeTestInert = HydrangeaDurabilityRuntimeFactory { _, _, _ in
        throw NodeTestFailure(message: "Durability runtime intentionally unavailable")
    }
}

final class NodeTestListener: SyncListener, @unchecked Sendable {
    enum Mode: Sendable {
        case succeeds
        case fails(String)
    }

    struct Snapshot: Sendable, Equatable {
        let generation: Int
        let transport: ListenerTransport
        let startCalls: Int
        let stopCalls: Int
        let isLive: Bool
    }

    let generation: Int
    let transport: ListenerTransport
    private let mode: Mode
    private let lock = NSLock()
    private var startCalls = 0
    private var stopCalls = 0
    private var isLive = false
    private var continuation: AsyncStream<any FrameChannel>.Continuation?

    init(generation: Int, transport: ListenerTransport, mode: Mode) {
        self.generation = generation
        self.transport = transport
        self.mode = mode
    }

    func start() throws -> AsyncStream<any FrameChannel> {
        lock.nodeTestWithLock { startCalls += 1 }
        if case .fails(let message) = mode { throw NodeTestFailure(message: message) }
        lock.nodeTestWithLock { isLive = true }
        return AsyncStream { continuation in
            self.lock.nodeTestWithLock { self.continuation = continuation }
        }
    }

    func stop() {
        let continuation = lock.nodeTestWithLock { () -> AsyncStream<any FrameChannel>.Continuation? in
            stopCalls += 1
            isLive = false
            defer { self.continuation = nil }
            return self.continuation
        }
        continuation?.finish()
    }

    func snapshot() -> Snapshot {
        lock.nodeTestWithLock {
            Snapshot(
                generation: generation,
                transport: transport,
                startCalls: startCalls,
                stopCalls: stopCalls,
                isLive: isLive)
        }
    }
}

final class NodeTestListenerProbe: SyncListener, @unchecked Sendable {
    struct Snapshot: Sendable, Equatable {
        let startCalls: Int
        let stopCalls: Int
    }

    private let base: any SyncListener
    private let lock = NSLock()
    private var startCalls = 0
    private var stopCalls = 0

    init(_ base: any SyncListener) { self.base = base }

    func start() throws -> AsyncStream<any FrameChannel> {
        lock.nodeTestWithLock { startCalls += 1 }
        return try base.start()
    }

    func stop() {
        lock.nodeTestWithLock { stopCalls += 1 }
        base.stop()
    }

    func snapshot() -> Snapshot {
        lock.nodeTestWithLock { Snapshot(startCalls: startCalls, stopCalls: stopCalls) }
    }
}

final class NodeTestRelayRoomSocket: RelayRoomSocket, @unchecked Sendable {
    private let stream: AsyncStream<RelayWebSocket.Message>
    private let continuation: AsyncStream<RelayWebSocket.Message>.Continuation
    private let lock = NSLock()
    private var closeCalls = 0

    init() {
        let channel = AsyncStream<RelayWebSocket.Message>.makeStream()
        stream = channel.stream
        continuation = channel.continuation
    }

    func messages() -> AsyncStream<RelayWebSocket.Message> { stream }
    func send(_ data: Data) {}

    func close() {
        lock.nodeTestWithLock { closeCalls += 1 }
        continuation.finish()
    }

    func recordedCloseCalls() -> Int { lock.nodeTestWithLock { closeCalls } }
}

actor NodeTestCountingPairedStore: PairedDeviceStore {
    private let base: any PairedDeviceStore
    private let tombstoneGate: NodeTestSuspensionGate?
    private var upsertCalls = 0
    private var tombstoneCalls = 0

    init(base: any PairedDeviceStore, tombstoneGate: NodeTestSuspensionGate? = nil) {
        self.base = base
        self.tombstoneGate = tombstoneGate
    }

    func device(_ id: String) async -> PairedDevice? { await base.device(id) }
    func all() async -> [PairedDevice] { await base.all() }
    func upsert(_ device: PairedDevice) async {
        upsertCalls += 1
        await base.upsert(device)
    }
    func remove(_ id: String) async { await base.remove(id) }
    func tombstones() async -> [MeshTombstone] { await base.tombstones() }
    func tombstone(_ tombstone: MeshTombstone) async {
        await base.tombstone(tombstone)
        tombstoneCalls += 1
        if tombstoneCalls == 1, let tombstoneGate { await tombstoneGate.wait() }
    }
    func removeTombstone(_ id: String) async { await base.removeTombstone(id) }
    func isTombstoned(_ id: String) async -> Bool { await base.isTombstoned(id) }
    func recordedUpserts() -> Int { upsertCalls }
}

enum NodeTestClientHandler: String, CaseIterable, Hashable, Sendable {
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

enum NodeTestPairingRace: Sendable {
    case cancellationWins
    case commitWins
}

struct NodeTestSentCommand: Sendable, Equatable {
    enum Kind: Sendable, Equatable {
        case chat(requestID: String?)
        case project(requestID: String?)
        case other
    }

    let kind: Kind
    let deviceID: String
    let chatWaitersAtSend: Int
    let projectWaitersAtSend: Int
}

final class NodeTestPeerClientRuntime: HydrangeaPeerClientRuntime, @unchecked Sendable {
    struct Snapshot: Sendable {
        let generationID: UInt64
        let storeIdentity: ObjectIdentifier
        let storeLoadCalls: Int
        let loadedDeviceIDs: [String]
        let handlerInstallationEntries: Int
        let handlerInstallationCompletions: Int
        let installedHandlers: Set<NodeTestClientHandler>
        let handlersAtStart: Set<NodeTestClientHandler>
        let startEntries: Int
        let startCalls: Int
        let stopCalls: Int
        let published: Bool
        let isLive: Bool
        let presenceEmissions: Int
        let pairAttempts: Int
        let committedPins: [String]
        let reconcileCalls: Int
        let sentCommands: [NodeTestSentCommand]
        /// The `startChat` payloads as sent, in order — `sentCommands` keeps only the request id,
        /// so this is where a test reads a field the node is supposed to carry onto the wire.
        let sentStartChats: [StartChatRequest]
        let localAddressUpdates: [PeerAddresses?]
        let pathChanges: Int
        let headObserverInstallCalls: Int
        let hydrangeaHeadFetchCalls: Int
    }

    let generationID: UInt64
    let storeIdentity: ObjectIdentifier
    let hydrangeaHeadFetchSignal = NodeTestCounterSignal()

    private let store: any PairedDeviceStore
    private let suspension: NodeTestSuspension?
    private let gate: NodeTestSuspensionGate
    private let pairingRace: NodeTestPairingRace
    private let pairingDevice: PairedDevice
    private let waiterCounts: @Sendable () async -> (Int, Int)
    private let sendShouldSucceed: @Sendable () -> Bool
    private let recordLifecycle: @Sendable (String) -> Void
    private let sendSignal: NodeTestCounterSignal
    private let lock = NSLock()
    private let presenceStream: AsyncStream<[PeerClient.PeerPresence]>
    private let presenceContinuation: AsyncStream<[PeerClient.PeerPresence]>.Continuation

    private var storeLoadCalls = 1
    private var loadedDevices: [PairedDevice]
    private var handlerInstallationEntries = 0
    private var handlerInstallationCompletions = 0
    private var installedHandlers: Set<NodeTestClientHandler> = []
    private var handlersAtStart: Set<NodeTestClientHandler> = []
    private var startEntries = 0
    private var startCalls = 0
    private var stopCalls = 0
    private var published = false
    private var presenceEmissions = 0
    private var pairAttempts = 0
    private var committedPins: [String] = []
    private var reconcileCalls = 0
    private var sentCommands: [NodeTestSentCommand] = []
    private var sentStartChats: [StartChatRequest] = []
    private var localAddressUpdates: [PeerAddresses?] = []
    private var pathChanges = 0
    private var headObserverInstallCalls = 0
    private var hydrangeaHeadFetchCalls = 0
    private var hydrangeaHeadObserver:
        (@Sendable (HydrangeaHead, String) async -> Void)?
    private var meshRosterHandler: (@Sendable (MeshRosterPush, String) async -> Void)?
    private var castIngestHandler:
        (@Sendable (PeerClient.PeerCastEvent, String) async -> Void)?
    private var chatStartedHandler: (@Sendable (WireChatStarted, String) async -> Void)?
    private var projectCreatedHandler: (@Sendable (WireProjectCreated, String) async -> Void)?

    init(
        generationID: UInt64,
        store: any PairedDeviceStore,
        loadedDevices: [PairedDevice],
        suspension: NodeTestSuspension?,
        gate: NodeTestSuspensionGate,
        pairingRace: NodeTestPairingRace,
        pairingDevice: PairedDevice,
        waiterCounts: @escaping @Sendable () async -> (Int, Int),
        sendShouldSucceed: @escaping @Sendable () -> Bool,
        recordLifecycle: @escaping @Sendable (String) -> Void,
        sendSignal: NodeTestCounterSignal
    ) {
        let channel = AsyncStream<[PeerClient.PeerPresence]>.makeStream()
        self.generationID = generationID
        self.storeIdentity = ObjectIdentifier(store as AnyObject)
        self.store = store
        self.loadedDevices = loadedDevices
        self.suspension = suspension
        self.gate = gate
        self.pairingRace = pairingRace
        self.pairingDevice = pairingDevice
        self.waiterCounts = waiterCounts
        self.sendShouldSucceed = sendShouldSucceed
        self.recordLifecycle = recordLifecycle
        self.sendSignal = sendSignal
        self.presenceStream = channel.stream
        self.presenceContinuation = channel.continuation
    }

    func setMeshRosterHandler(
        _ handler: @escaping @Sendable (MeshRosterPush, String) async -> Void
    ) async {
        lock.nodeTestWithLock {
            handlerInstallationEntries += 1
            meshRosterHandler = handler
        }
        if suspension == .clientHandlerInstallation, generationID == 1 { await gate.wait() }
        completeHandler(.meshRoster)
    }

    func setRunnerPoolCredentialHandler(
        _ handler: @escaping @Sendable (WireRunnerPoolCredential) async -> Void
    ) async {
        _ = handler
        enterAndCompleteHandler(.runnerPoolCredential)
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
        enterAndCompleteHandler(.credentials)
    }

    func setIntelligenceExecutor(
        _ handler: @escaping @Sendable (WireIntelligenceRequest) async -> WireIntelligenceResult
    ) async {
        _ = handler
        enterAndCompleteHandler(.intelligence)
    }

    func setCastHandlers(
        cursors: @escaping @Sendable () async -> [CastCursor],
        ingest: @escaping @Sendable (PeerClient.PeerCastEvent, String) async -> Void
    ) async {
        _ = cursors
        lock.nodeTestWithLock { castIngestHandler = ingest }
        enterAndCompleteHandler(.cast)
    }

    func setRevertHandler(
        _ handler: @escaping @Sendable (SessionID, UInt64, UInt64?, String) async -> Void
    ) async {
        _ = handler
        enterAndCompleteHandler(.revert)
    }

    func setChatStartedHandler(
        _ handler: @escaping @Sendable (WireChatStarted, String) async -> Void
    ) async {
        lock.nodeTestWithLock { chatStartedHandler = handler }
        enterAndCompleteHandler(.chatStarted)
    }

    func setProjectCreatedHandler(
        _ handler: @escaping @Sendable (WireProjectCreated, String) async -> Void
    ) async {
        lock.nodeTestWithLock { projectCreatedHandler = handler }
        enterAndCompleteHandler(.projectCreated)
    }

    func setAppMessageHandler(
        _ handler: @escaping @Sendable (String, JSONValue, String) async -> Void
    ) async {
        _ = handler
        enterAndCompleteHandler(.appMessage)
    }

    func setLocalAddresses(_ addresses: PeerAddresses?) async {
        lock.nodeTestWithLock { localAddressUpdates.append(addresses) }
    }

    func start() async throws -> AsyncStream<[PeerClient.PeerPresence]> {
        lock.nodeTestWithLock {
            startEntries += 1
            handlersAtStart = installedHandlers
        }
        if suspension == .clientStart, generationID == 1 { await gate.wait() }
        let initial = lock.nodeTestWithLock { () -> [PeerClient.PeerPresence] in
            startCalls += 1
            if !loadedDevices.isEmpty { reconcileCalls += 1 }
            return loadedDevices.map(Self.presence)
        }
        recordLifecycle("client-start:\(generationID)")
        presenceContinuation.yield(initial)
        return presenceStream
    }

    func stop() async {
        lock.nodeTestWithLock { stopCalls += 1 }
        recordLifecycle("client-stop:\(generationID)")
        presenceContinuation.finish()
    }

    func presences() async -> [PeerClient.PeerPresence] {
        lock.nodeTestWithLock { loadedDevices.map(Self.presence) }
    }

    func reconcile() async { lock.nodeTestWithLock { reconcileCalls += 1 } }

    func pair(with code: String) async throws -> PeerClient.PeerPresence {
        _ = code
        lock.nodeTestWithLock { pairAttempts += 1 }
        switch pairingRace {
        case .cancellationWins:
            if suspension == .outboundPairing { await gate.wait() }
            try Task.checkCancellation()
            await commitPairingPin()
        case .commitWins:
            await commitPairingPin()
            if suspension == .outboundPairing { await gate.wait() }
        }
        recordLifecycle("pair-complete:\(generationID)")
        return Self.presence(pairingDevice)
    }

    func pushRoster(_ push: MeshRosterPush) async { _ = push }
    func pushCredentialRevocation(_ tombstones: [CredentialTombstone]) async { _ = tombstones }
    func networkPathChanged() async { lock.nodeTestWithLock { pathChanges += 1 } }

    func openRemoteSession(
        _ sessionID: SessionID,
        on deviceID: String,
        sinceSeq: UInt64?
    ) async -> AsyncStream<PeerClient.RemoteSessionUpdate> {
        let key = RemoteSessionKey(deviceID: deviceID, sessionID: sessionID)
        let (stream, continuation) = AsyncStream<PeerClient.RemoteSessionUpdate>.makeStream()
        let scripted = lock.nodeTestWithLock { () -> Bool in
            remoteSessionOpenLog.append(RemoteSessionOpen(key: key, sinceSeq: sinceSeq))
            guard scriptsRemoteSessions else { return false }
            // As `PeerClient`: a second open of the same key finishes the first.
            remoteSessionStreams[key]?.finish()
            remoteSessionStreams[key] = continuation
            return true
        }
        if !scripted { continuation.finish() }
        return stream
    }

    func closeRemoteSession() async {
        let open = lock.nodeTestWithLock { () -> [AsyncStream<PeerClient.RemoteSessionUpdate>.Continuation] in
            closeAllRemoteSessionsCount += 1
            defer { remoteSessionStreams.removeAll() }
            return Array(remoteSessionStreams.values)
        }
        for continuation in open { continuation.finish() }
    }

    // MARK: Tenancy T4 view-layer scripting (opt-in; the defaults above are unchanged unless a test asks)

    struct RemoteSessionKey: Hashable, Sendable {
        let deviceID: String
        let sessionID: SessionID
    }

    struct RemoteSessionOpen: Sendable, Equatable {
        let key: RemoteSessionKey
        let sinceSeq: UInt64?
    }

    /// From now on `openRemoteSession` returns a live stream per (device, session) that a test feeds with
    /// `yieldRemoteSession`, instead of a finished one.
    func scriptRemoteSessions() {
        lock.nodeTestWithLock { scriptsRemoteSessions = true }
    }

    /// Yields one update on the open scripted stream for (device, session); false when none is open.
    @discardableResult
    func yieldRemoteSession(
        _ update: PeerClient.RemoteSessionUpdate, session sessionID: SessionID, on deviceID: String
    ) -> Bool {
        let continuation = lock.nodeTestWithLock {
            remoteSessionStreams[RemoteSessionKey(deviceID: deviceID, sessionID: sessionID)]
        }
        guard let continuation else { return false }
        continuation.yield(update)
        return true
    }

    /// As `PeerClient` on a dropped connection: yields `.disconnected` to every open scripted stream on the device and
    /// finishes them.
    func disconnectRemoteSessions(on deviceID: String) {
        let open = lock.nodeTestWithLock { () -> [AsyncStream<PeerClient.RemoteSessionUpdate>.Continuation] in
            let keys = remoteSessionStreams.keys.filter { $0.deviceID == deviceID }
            defer { for key in keys { remoteSessionStreams[key] = nil } }
            return keys.compactMap { remoteSessionStreams[$0] }
        }
        for continuation in open {
            continuation.yield(.disconnected)
            continuation.finish()
        }
    }

    /// Whether a scripted stream for (device, session) is open now.
    func remoteSessionIsOpen(_ sessionID: SessionID, on deviceID: String) -> Bool {
        lock.nodeTestWithLock {
            remoteSessionStreams[RemoteSessionKey(deviceID: deviceID, sessionID: sessionID)] != nil
        }
    }

    /// Every `openRemoteSession` call, in order.
    var remoteSessionOpens: [RemoteSessionOpen] {
        lock.nodeTestWithLock { remoteSessionOpenLog }
    }

    /// Every `closeRemoteSession(_:on:)` call, in order.
    var remoteSessionCloses: [RemoteSessionKey] {
        lock.nodeTestWithLock { remoteSessionCloseLog }
    }

    /// How many times `closeRemoteSession()` (every open remote session at once) was called.
    var closeAllRemoteSessionsCalls: Int {
        lock.nodeTestWithLock { closeAllRemoteSessionsCount }
    }

    func closeRemoteSession(_ sessionID: SessionID, on deviceID: String) async {
        let key = RemoteSessionKey(deviceID: deviceID, sessionID: sessionID)
        let continuation = lock.nodeTestWithLock { () -> AsyncStream<PeerClient.RemoteSessionUpdate>.Continuation? in
            remoteSessionCloseLog.append(key)
            return remoteSessionStreams.removeValue(forKey: key)
        }
        continuation?.finish()
        // Recorded and unsubscribed first; a held close then does not return until `releaseRemoteSessionCloses()`.
        await waitWhileHeld(.closes)
    }

    /// Yields `events` on the open scripted stream as one batch whose sequence numbers may skip, as the serving Mac
    /// does when it withholds a guest's events while the guest's project keys are stale and never replays them.
    @discardableResult
    func yieldRemoteSessionEvents(
        _ events: [AgentEvent], session sessionID: SessionID, on deviceID: String
    ) -> Bool {
        yieldRemoteSession(.events(events), session: sessionID, on: deviceID)
    }

    /// From now on `closeRemoteSession(_:on:)` records and unsubscribes at once but returns only after
    /// `releaseRemoteSessionCloses()`, so a test can act while the caller's close is in progress.
    func holdRemoteSessionCloses() {
        lock.nodeTestWithLock { holdsCloses = true }
    }

    func releaseRemoteSessionCloses() {
        release(.closes)
    }

    /// From now on `fetchTranscript` records the call and then returns only after `releaseTranscriptFetches()`.
    func holdTranscriptFetches() {
        lock.nodeTestWithLock { holdsFetches = true }
    }

    func releaseTranscriptFetches() {
        release(.fetches)
    }

    private enum HeldCall { case closes, fetches }

    private func waitWhileHeld(_ call: HeldCall) async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let resumeNow = lock.nodeTestWithLock { () -> Bool in
                switch call {
                case .closes:
                    guard holdsCloses else { return true }
                    heldCloses.append(continuation)
                case .fetches:
                    guard holdsFetches else { return true }
                    heldFetches.append(continuation)
                }
                return false
            }
            if resumeNow { continuation.resume() }
        }
    }

    private func release(_ call: HeldCall) {
        let waiting = lock.nodeTestWithLock { () -> [CheckedContinuation<Void, Never>] in
            switch call {
            case .closes:
                holdsCloses = false
                defer { heldCloses = [] }
                return heldCloses
            case .fetches:
                holdsFetches = false
                defer { heldFetches = [] }
                return heldFetches
            }
        }
        for continuation in waiting { continuation.resume() }
    }

    /// Answers every later `fetchTranscript` with these updates for (session, afterSeq, device) instead of the
    /// harness default (`.disconnected` at once). nil restores the default.
    func scriptTranscriptFetch(
        _ answer: (@Sendable (SessionID, UInt64, String) -> [PeerClient.TranscriptFetchUpdate])?
    ) {
        lock.nodeTestWithLock { transcriptFetchScript = answer }
    }

    /// Every `fetchTranscript` call as (session, afterSeq, device), in order.
    var transcriptFetches: [(sessionID: SessionID, afterSeq: UInt64, deviceID: String)] {
        lock.nodeTestWithLock { transcriptFetchLog }
    }

    /// What every later `fetchDiff` answers (the default is `.notConnected`).
    func setFetchDiffResult(_ result: PeerDiffResult) {
        lock.nodeTestWithLock { fetchDiffResult = result }
    }

    /// Every `fetchDiff` call as (session, device, timeout), in order.
    var diffFetches: [(sessionID: SessionID, deviceID: String, timeout: Duration)] {
        lock.nodeTestWithLock { diffFetchLog }
    }

    func fetchDiff(
        _ sessionID: SessionID, on deviceID: String, timeout: Duration
    ) async -> PeerDiffResult {
        lock.nodeTestWithLock {
            diffFetchLog.append((sessionID, deviceID, timeout))
            return fetchDiffResult
        }
    }

    private var scriptsRemoteSessions = false
    private var remoteSessionStreams:
        [RemoteSessionKey: AsyncStream<PeerClient.RemoteSessionUpdate>.Continuation] = [:]
    private var remoteSessionOpenLog: [RemoteSessionOpen] = []
    private var remoteSessionCloseLog: [RemoteSessionKey] = []
    private var closeAllRemoteSessionsCount = 0
    private var transcriptFetchScript:
        (@Sendable (SessionID, UInt64, String) -> [PeerClient.TranscriptFetchUpdate])?
    private var transcriptFetchLog: [(sessionID: SessionID, afterSeq: UInt64, deviceID: String)] = []
    private var fetchDiffResult: PeerDiffResult = .notConnected
    private var diffFetchLog: [(sessionID: SessionID, deviceID: String, timeout: Duration)] = []
    private var holdsCloses = false
    private var heldCloses: [CheckedContinuation<Void, Never>] = []
    private var holdsFetches = false
    private var heldFetches: [CheckedContinuation<Void, Never>] = []

    func sendRemoteInput(
        _ input: AgentInput,
        to sessionID: SessionID,
        on deviceID: String
    ) async -> SyncClient.SendResult {
        _ = input
        _ = sessionID
        _ = deviceID
        return lock.nodeTestWithLock { sendResultOverride } ?? .sent
    }
    func respondRemoteApproval(
        _ id: ApprovalID,
        _ decision: Decision,
        on deviceID: String
    ) async -> SyncClient.SendResult {
        _ = id
        _ = decision
        _ = deviceID
        return lock.nodeTestWithLock { sendResultOverride } ?? .sent
    }

    /// Makes both send calls answer `result` (nil: back to the harness default — `.sent` for an
    /// approval answer, and for a command whatever `setSendSucceeds` says).
    func setSendResult(_ result: SyncClient.SendResult?) {
        lock.nodeTestWithLock { sendResultOverride = result }
    }
    private var sendResultOverride: SyncClient.SendResult?

    func sendCommand(_ message: ClientMsg, to deviceID: String) async -> SyncClient.SendResult {
        let counts = await waiterCounts()
        let kind: NodeTestSentCommand.Kind
        switch message {
        case .startChat(let request): kind = .chat(requestID: request.requestID)
        case .createProject(let request): kind = .project(requestID: request.requestID)
        default: kind = .other
        }
        lock.nodeTestWithLock {
            sentCommands.append(NodeTestSentCommand(
                kind: kind,
                deviceID: deviceID,
                chatWaitersAtSend: counts.0,
                projectWaitersAtSend: counts.1))
            if case .startChat(let request) = message { sentStartChats.append(request) }
        }
        await sendSignal.record()
        return lock.nodeTestWithLock { sendResultOverride } ?? (sendShouldSucceed() ? .sent : .noSession)
    }

    func fetchTranscript(
        _ sessionID: SessionID,
        afterSeq: UInt64,
        from deviceID: String
    ) async -> AsyncStream<PeerClient.TranscriptFetchUpdate> {
        let script = lock.nodeTestWithLock {
            () -> (@Sendable (SessionID, UInt64, String) -> [PeerClient.TranscriptFetchUpdate])? in
            transcriptFetchLog.append((sessionID, afterSeq, deviceID))
            return transcriptFetchScript
        }
        await waitWhileHeld(.fetches)
        let updates = script?(sessionID, afterSeq, deviceID) ?? [.disconnected]
        return AsyncStream { continuation in
            for update in updates { continuation.yield(update) }
            continuation.finish()
        }
    }

    func canTransfer(to deviceID: String) async -> Bool {
        _ = deviceID
        return false
    }

    func openTransferChannel(to deviceID: String) async -> (any TransferChannel)? {
        _ = deviceID
        return nil
    }
    func closeTransferChannel(to deviceID: String) async { _ = deviceID }
    func setHydrangeaHeadObserver(
        _ observer: @escaping @Sendable (HydrangeaHead, String) async -> Void
    ) async {
        lock.nodeTestWithLock {
            headObserverInstallCalls += 1
            hydrangeaHeadObserver = observer
        }
    }
    func fetchHydrangeaHeads(
        projectUUID: UUID?,
        from deviceID: String
    ) async -> [HydrangeaHead]? {
        _ = projectUUID
        _ = deviceID
        lock.nodeTestWithLock { hydrangeaHeadFetchCalls += 1 }
        await hydrangeaHeadFetchSignal.record()
        if suspension == .hydrangeaHeadFetch, generationID == 1 { await gate.wait() }
        return nil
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
    /// Every retained-roots fetch the producer's transport made, as (peer, manifest, known count);
    /// answers with `known` plus one root, so a caller can see the reply came from here.
    var retainedRootsFetches: [(peer: String, manifestID: String, known: Int)] {
        lock.nodeTestWithLock { retainedRootsFetchLog }
    }
    private var retainedRootsFetchLog: [(peer: String, manifestID: String, known: Int)] = []
    func fetchHydrangeaRetainedRoots(
        for head: HydrangeaHead, known: [HydrangeaRetainedRestoreRoot], from deviceID: String
    ) async -> [HydrangeaRetainedRestoreRoot]? {
        lock.nodeTestWithLock {
            retainedRootsFetchLog.append((deviceID, head.manifestID, known.count))
        }
        return known + [HydrangeaRetainedRestoreRoot(
            manifestID: "runtime-root", ownerGeneration: 1, snapshotSeq: 1,
            successorCheckpointManifestID: head.manifestID)]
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
        return nil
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
    func refreshAfterWake(reconnectStaleTransports: Bool) async {
        _ = reconnectStaleTransports
    }

    func emitPresence(_ presences: [PeerClient.PeerPresence]) {
        lock.nodeTestWithLock { presenceEmissions += 1 }
        presenceContinuation.yield(presences)
    }

    func emitChatStarted(_ outcome: WireChatStarted, from deviceID: String) async {
        let handler = lock.nodeTestWithLock { chatStartedHandler }
        await handler?(outcome, deviceID)
    }

    func emitProjectCreated(_ outcome: WireProjectCreated, from deviceID: String) async {
        let handler = lock.nodeTestWithLock { projectCreatedHandler }
        await handler?(outcome, deviceID)
    }

    func emitCast(_ event: PeerClient.PeerCastEvent, from deviceID: String) async {
        let handler = lock.nodeTestWithLock { castIngestHandler }
        await handler?(event, deviceID)
    }

    func emitHydrangeaHead(_ head: HydrangeaHead, from deviceID: String) async {
        let observer = lock.nodeTestWithLock { hydrangeaHeadObserver }
        await observer?(head, deviceID)
    }

    func markPublished() { lock.nodeTestWithLock { published = true } }

    func snapshot() -> Snapshot {
        lock.nodeTestWithLock {
            Snapshot(
                generationID: generationID,
                storeIdentity: storeIdentity,
                storeLoadCalls: storeLoadCalls,
                loadedDeviceIDs: loadedDevices.map(\.deviceID).sorted(),
                handlerInstallationEntries: handlerInstallationEntries,
                handlerInstallationCompletions: handlerInstallationCompletions,
                installedHandlers: installedHandlers,
                handlersAtStart: handlersAtStart,
                startEntries: startEntries,
                startCalls: startCalls,
                stopCalls: stopCalls,
                published: published,
                isLive: published && stopCalls == 0,
                presenceEmissions: presenceEmissions,
                pairAttempts: pairAttempts,
                committedPins: committedPins,
                reconcileCalls: reconcileCalls,
                sentCommands: sentCommands,
                sentStartChats: sentStartChats,
                localAddressUpdates: localAddressUpdates,
                pathChanges: pathChanges,
                headObserverInstallCalls: headObserverInstallCalls,
                hydrangeaHeadFetchCalls: hydrangeaHeadFetchCalls)
        }
    }

    private func enterAndCompleteHandler(_ handler: NodeTestClientHandler) {
        lock.nodeTestWithLock { handlerInstallationEntries += 1 }
        completeHandler(handler)
    }

    private func completeHandler(_ handler: NodeTestClientHandler) {
        lock.nodeTestWithLock {
            installedHandlers.insert(handler)
            handlerInstallationCompletions += 1
        }
    }

    private func commitPairingPin() async {
        await store.upsert(pairingDevice)
        lock.nodeTestWithLock {
            committedPins.append(pairingDevice.deviceID)
            loadedDevices.removeAll { $0.deviceID == pairingDevice.deviceID }
            loadedDevices.append(pairingDevice)
        }
        recordLifecycle("pair-pin:\(generationID)")
    }

    private static func presence(_ device: PairedDevice) -> PeerClient.PeerPresence {
        PeerClient.PeerPresence(
            deviceID: device.deviceID,
            label: device.label,
            kind: device.kind,
            connected: true,
            grantedScope: device.scope)
    }
}

final class NodeTestLANDiscoveryRuntime: HydrangeaLANDiscoveryRuntime, @unchecked Sendable {
    struct Snapshot: Sendable, Equatable {
        let generationID: UInt64
        let startCalls: Int
        let stopCalls: Int
    }

    let generationID: UInt64
    private let recordLifecycle: @Sendable (String) -> Void
    private let lock = NSLock()
    private var startCalls = 0
    private var stopCalls = 0

    init(generationID: UInt64, recordLifecycle: @escaping @Sendable (String) -> Void) {
        self.generationID = generationID
        self.recordLifecycle = recordLifecycle
    }

    func start() async {
        lock.nodeTestWithLock { startCalls += 1 }
        recordLifecycle("browser-start:\(generationID)")
    }
    func stop() async {
        lock.nodeTestWithLock { stopCalls += 1 }
        recordLifecycle("browser-stop:\(generationID)")
    }
    func endpoint(forFingerprint fingerprint: String) async -> PeerEndpoint? {
        _ = fingerprint
        return nil
    }
    func snapshot() -> Snapshot {
        lock.nodeTestWithLock {
            Snapshot(generationID: generationID, startCalls: startCalls, stopCalls: stopCalls)
        }
    }
}

final class NodeTestPathMonitorRuntime: HydrangeaPathMonitorRuntime, @unchecked Sendable {
    struct Snapshot: Sendable, Equatable {
        let generationID: UInt64
        let startCalls: Int
        let stopCalls: Int
    }

    let generationID: UInt64
    private let onChange: @Sendable () -> Void
    private let recordLifecycle: @Sendable (String) -> Void
    private let lock = NSLock()
    private var startCalls = 0
    private var stopCalls = 0

    init(
        generationID: UInt64,
        onChange: @escaping @Sendable () -> Void,
        recordLifecycle: @escaping @Sendable (String) -> Void
    ) {
        self.generationID = generationID
        self.onChange = onChange
        self.recordLifecycle = recordLifecycle
    }

    func start() async {
        lock.nodeTestWithLock { startCalls += 1 }
        recordLifecycle("path-start:\(generationID)")
    }
    func stop() async {
        lock.nodeTestWithLock { stopCalls += 1 }
        recordLifecycle("path-stop:\(generationID)")
    }
    func emitChange() { onChange() }
    func snapshot() -> Snapshot {
        lock.nodeTestWithLock {
            Snapshot(generationID: generationID, startCalls: startCalls, stopCalls: stopCalls)
        }
    }
}

actor NodeTestHostDelegate: HydrangeaHostDelegate {
    struct Closure: Sendable, Equatable {
        let requestID: UUID
        let reason: HydrangeaInboundPairingCloseReason
    }

    private var pairingRequests: [HydrangeaInboundPairingRequest] = []
    private var pairingClosures: [Closure] = []
    private var directStartRequests: [StartChatRequest] = []
    private let advertisedCapabilities: WireCapabilities

    init(advertisedCapabilities: WireCapabilities = WireCapabilities(
        canModifyToolInput: true,
        allowAlwaysScopes: []
    )) {
        self.advertisedCapabilities = advertisedCapabilities
    }

    func inboundPairingConfirmationRequested(_ request: HydrangeaInboundPairingRequest) async {
        pairingRequests.append(request)
    }

    func inboundPairingConfirmationClosed(
        requestID: UUID,
        reason: HydrangeaInboundPairingCloseReason
    ) async {
        pairingClosures.append(Closure(requestID: requestID, reason: reason))
    }

    func requests() -> [HydrangeaInboundPairingRequest] { pairingRequests }
    func closures() -> [Closure] { pairingClosures }
    func directStarts() -> [StartChatRequest] { directStartRequests }

    func hostSnapshot() async -> HydrangeaHostSnapshot {
        HydrangeaHostSnapshot(
            hostInfo: HostInfo(hostID: "node-test-host", hostName: "Node Test Host"),
            hostKind: .mac,
            capabilities: advertisedCapabilities,
            modelCatalog: .empty,
            intelligenceCatalog: .empty)
    }

    func sessionSummaries() async -> [WireSessionSummary] { [] }
    func sessionSnapshot(_ id: SessionID, sinceSeq: UInt64?) async -> SessionSnapshot? { nil }
    func respondToApproval(
        _ id: ApprovalID, _ decision: Decision, by responder: String
    ) async throws {}
    func resolveOwnedApproval(
        _ id: ApprovalID, _ decision: Decision, by responder: String
    ) async throws {}
    func sendInput(_ id: SessionID, _ input: AgentInput) async throws {}
    func interrupt(_ id: SessionID, reason: String? = nil) async throws {}
    func skipToolCall(_ id: SessionID, toolCallID: String) async throws {}
    func revert(_ id: SessionID, toSeq: UInt64) async throws {}
    func stopBackgroundWatches(_ id: SessionID) async throws {}
    func releaseLocks(_ id: SessionID) async throws {}
    func cancelQueuedMessage(_ id: SessionID, _ messageID: UUID) async throws {}
    func resolveProcessStall(_ id: SessionID, stallID: String, kill: Bool) async throws {}
    func dashboardSnapshot() async -> DashboardSnapshot { .empty }
    func startChat(_ request: StartChatRequest) async throws {
        directStartRequests.append(request)
    }
    func captureTodo(_ request: CaptureTodoRequest) async throws {}
    func dispatchTodo(_ id: TodoID, in projectID: ProjectID) async throws {}
    func remoteSetTodoStatus(_ id: TodoID, _ status: TodoStatus) async throws {}
    func remoteDeleteTodo(_ id: TodoID) async throws {}
    func createProject(_ request: WireCreateProjectRequest) async throws -> WireProjectCreated {
        WireProjectCreated(requestID: request.requestID, error: "unsupported in node tests")
    }
    func renameSession(_ id: SessionID, to title: String) async throws {}
    func setFavorite(_ id: SessionID, _ favorite: Bool) async throws {}
    func setArchived(_ id: SessionID, _ archived: Bool) async throws {}
    func markSessionDoneRemote(_ id: SessionID) async throws {}
    func deleteSessionRemote(_ id: SessionID) async throws {}
    func integrate(_ id: SessionID, _ mode: IntegrationMode) async throws {}
    func discard(_ id: SessionID) async throws {}
    func setSessionModel(_ id: SessionID, _ model: String?) async throws {}
    func setSessionEffort(_ id: SessionID, _ effort: String?) async throws {}
    func setSessionIntelligence(_ id: SessionID, level: Int) async throws {}
    func setSessionAuto(_ id: SessionID, _ auto: Bool) async throws {}
    func setSessionAutoShip(_ id: SessionID, _ autoShip: Bool) async throws {}
    func setSessionShipBranch(_ id: SessionID, _ branch: String?) async throws {}
    func sessionDiff(_ id: SessionID) async -> WireSessionDiff? { nil }
    func transcriptBatch(
        _ id: SessionID, afterSeq: UInt64
    ) async -> HydrangeaTranscriptBatch? { nil }
    func beginAgentLogin(
        _ request: WireAgentLoginBegin,
        from deviceID: String
    ) async -> AsyncStream<HydrangeaAgentLoginEvent> {
        AsyncStream { $0.finish() }
    }
    func deliverAgentLoginCallback(_ callback: WireAgentLoginCallback) async {}
    func cancelAgentLogin(requestID: String) async {}
    func providerAuthStatuses() async -> [WireProviderAuthStatus] { [] }
    func hostEvents() async -> AsyncStream<HydrangeaHostEvent> {
        AsyncStream { _ in }
    }
}

final class NodeTestRuntime: HydrangeaNodeMigrationHook, @unchecked Sendable {
    struct HostSnapshot: Sendable, Equatable {
        let generation: Int
        let startCalls: Int
        let stopCalls: Int
    }

    struct Snapshot: Sendable {
        let hosts: [HostSnapshot]
        let listeners: [NodeTestListener.Snapshot]
        let committedGenerationIDs: [UInt64]
        let committedClientGenerationIDs: [UInt64]
        let clients: [NodeTestPeerClientRuntime.Snapshot]
        let discoveries: [NodeTestLANDiscoveryRuntime.Snapshot]
        let pathMonitors: [NodeTestPathMonitorRuntime.Snapshot]
        let outstandingChatWaiters: Int
        let outstandingProjectWaiters: Int
        let lifecycle: [String]
        let tailnetStopCalls: Int
        let storeInstanceCount: Int
    }

    private struct HostRecord {
        let generation: Int
        let host: SyncHost
        let bridge: HydrangeaServerBridgeAdapter
        let store: NodeTestCountingPairedStore
        var startCalls = 0
        var stopCalls = 0
        var connections: AsyncStream<any FrameChannel>?
        var listener: (any SyncListener)?
    }

    let delegate = NodeTestHostDelegate()
    let gate = NodeTestSuspensionGate()
    let sendSignal = NodeTestCounterSignal()
    let clientCommitSignal = NodeTestCounterSignal()
    /// Counts `nodeServerDidCommit` calls as they arrive, and parks them on `serverCommitGate`
    /// once `holdServerCommitFold()` is called.
    let serverCommitArrivals = NodeTestCounterSignal()
    let serverCommitGate = NodeTestSuspensionGate()
    private var holdsServerCommit = false
    let timeoutClock: NodeTestClockProbe?
    /// When set, only sleeps of these durations reach `timeoutClock`; every other node timer
    /// stays on the real clock. A probe that models one seam needs this so the node's
    /// background maintenance timers can't be mistaken for the sleeper it is waiting on.
    private let probedSleepDurations: Set<Duration>?
    let castMigrationPort: NodeTestCastMigrationPort
    private let suspension: NodeTestSuspension?
    private let listenerModes: [ListenerTransport: NodeTestListener.Mode]
    private let pairedStoreURL: URL?
    private let relayInitialFailure: String?
    private let relayMembershipMinter:
        @Sendable (String) async throws -> WireRelayMembership
    private let lanCandidateHost: String?
    private let lanCandidatePort: UInt16?
    private let tailnetAddresses: (ip4: String?, ip6: String?)?
    private let durabilityDataSource: any HydrangeaDurabilityDataSource
    private let durabilityRuntimeFactory: HydrangeaDurabilityRuntimeFactory
    private let garbageCollectionMode: HydrangeaGCMode
    private let now: @Sendable () -> Date
    private let persistenceRuntime: HydrangeaPersistenceRuntime
    private let hostBridge: (any SyncHostBridge)?
    private let dispatchDelegate: (any HydrangeaDispatchDelegate)?
    private let hostConditions: (any HydrangeaHostConditionSource)?
    let ownerDeviceIDProvider: HydrangeaOwnerDeviceIDProvider
    /// When set, the identity loader answers with this instead of the fixed harness identity,
    /// sampled at the moment the load is CALLED (before any suspension) — so a test can change
    /// what the next load returns while an earlier load is still parked, the shape of a reset.
    private let identityOverride: (@Sendable () -> DeviceIdentity)?
    /// Under `.identityLoad`, only the first N loads park on the gate; later ones return at once.
    /// Lets a test hold ONE stale load while a fresh start runs to commit past it.
    private let identityLoadSuspensionLimit: Int
    private var identityLoads = 0
    /// The engine the harness injects and the tests assert against — the SAME instance, which is
    /// what lets a test check reference identity with `===` after the node has started.
    let lockEngine: HydrangeaLockManager
    private let pairingRace: NodeTestPairingRace
    private let pairingDevice: PairedDevice
    private let lock = NSLock()
    private let identity = DeviceIdentity()
    private let secretStore = NodeTestVerifiedSecretStore()
    private weak var node: HydrangeaNode?
    private var recordedPeerClientConfigs: [PeerClient.Config] = []
    private var hosts: [HostRecord] = []
    private var listeners: [NodeTestListener] = []
    private var committedGenerationIDs: [UInt64] = []
    private var committedClientGenerationIDs: [UInt64] = []
    private var clients: [NodeTestPeerClientRuntime] = []
    private var discoveries: [NodeTestLANDiscoveryRuntime] = []
    private var pathMonitors: [NodeTestPathMonitorRuntime] = []
    private var lifecycle: [String] = []
    private var pairedDevicePublications: [[HydrangeaPairedDevice]] = []
    private var tailnetStopCalls = 0
    private var storeInstanceCount = 0
    private var sendSucceeds = true

    init(
        suspension: NodeTestSuspension? = nil,
        listenerModes: [ListenerTransport: NodeTestListener.Mode] = [:],
        pairedStoreURL: URL? = nil,
        relayInitialFailure: String? = nil,
        relayMembershipMinter: @escaping @Sendable (String) async throws
            -> WireRelayMembership = { _ in
                WireRelayMembership(roomID: "test-room", token: "test-token")
            },
        lanCandidateHost: String? = "127.0.0.1",
        lanCandidatePort: UInt16? = 9_443,
        tailnetAddresses: (ip4: String?, ip6: String?)? =
            (ip4: "100.64.0.10", ip6: nil),
        durabilityDataSource: any HydrangeaDurabilityDataSource =
            NodeTestEmptyDurabilityDataSource(),
        durabilityRuntimeFactory: HydrangeaDurabilityRuntimeFactory = .live,
        garbageCollectionMode: HydrangeaGCMode =
            HydrangeaGarbageCollectionActivation.shippingMode,
        now: @escaping @Sendable () -> Date = {
            Date(timeIntervalSince1970: 1_704_164_645)
        },
        persistenceRuntime: HydrangeaPersistenceRuntime = .nodeTest,
        ownerDeviceIDProvider: HydrangeaOwnerDeviceIDProvider =
            HydrangeaOwnerDeviceIDProvider(),
        identityOverride: (@Sendable () -> DeviceIdentity)? = nil,
        identityLoadSuspensionLimit: Int = .max,
        lockEngine: HydrangeaLockManager = HydrangeaLockManager(),
        hostBridge: (any SyncHostBridge)? = nil,
        pairingRace: NodeTestPairingRace = .cancellationWins,
        pairingDevice: PairedDevice = nodeTestDevice(id: "node-test-paired-device"),
        timeoutClock: NodeTestClockProbe? = nil,
        probedSleepDurations: Set<Duration>? = nil,
        castMigrationPort: NodeTestCastMigrationPort = NodeTestCastMigrationPort(),
        dispatchDelegate: (any HydrangeaDispatchDelegate)? = nil,
        hostConditions: (any HydrangeaHostConditionSource)? = nil
    ) {
        self.hostConditions = hostConditions
        self.suspension = suspension
        self.listenerModes = listenerModes
        self.pairedStoreURL = pairedStoreURL
        self.relayInitialFailure = relayInitialFailure
        self.relayMembershipMinter = relayMembershipMinter
        self.lanCandidateHost = lanCandidateHost
        self.lanCandidatePort = lanCandidatePort
        self.tailnetAddresses = tailnetAddresses
        self.durabilityDataSource = durabilityDataSource
        self.durabilityRuntimeFactory = durabilityRuntimeFactory
        self.garbageCollectionMode = garbageCollectionMode
        self.now = now
        self.persistenceRuntime = persistenceRuntime
        self.ownerDeviceIDProvider = ownerDeviceIDProvider
        self.identityOverride = identityOverride
        self.identityLoadSuspensionLimit = identityLoadSuspensionLimit
        self.lockEngine = lockEngine
        self.hostBridge = hostBridge
        self.pairingRace = pairingRace
        self.pairingDevice = pairingDevice
        self.timeoutClock = timeoutClock
        self.probedSleepDurations = probedSleepDurations
        self.castMigrationPort = castMigrationPort
        self.dispatchDelegate = dispatchDelegate
    }

    /// Every `PeerClient.Config` the node built for a client generation, in order.
    func peerClientConfigs() -> [PeerClient.Config] {
        lock.nodeTestWithLock { recordedPeerClientConfigs }
    }

    private func recordPeerClientConfig(_ config: PeerClient.Config) {
        lock.nodeTestWithLock { recordedPeerClientConfigs.append(config) }
    }

    /// `configure` adjusts the harness configuration (the self kind, the always-on hint) before
    /// the node is built.
    func makeNode(
        enabled: Set<ListenerTransport>,
        configure: ((inout HydrangeaNode.Configuration) -> Void)? = nil
    ) -> HydrangeaNode {
        var dependencies = HydrangeaNodeServerDependencies(
            identityLoader: HydrangeaNodeIdentityLoader(
                load: { [self, identity] in
                    let loaded = identityOverride?() ?? identity
                    let ordinal = lock.withLock { identityLoads += 1; return identityLoads }
                    if suspension == .identityLoad, ordinal <= identityLoadSuspensionLimit {
                        await gate.wait()
                    }
                    return loaded
                }),
            pairedStoreFactory: HydrangeaPairedStoreFactory(
                makeStore: { [self] url in makeStore(url: url) },
                resetStore: { _, store in
                    for device in await store.all() { await store.remove(device.deviceID) }
                    for tombstone in await store.tombstones() {
                        await store.removeTombstone(tombstone.deviceID)
                    }
                }),
            pairedStoreURL: pairedStoreURL,
            listenerFactory: HydrangeaListenerFactory(
                makeLANListener: { [self] _ in makeLANCandidate() },
                makeComposite: { listeners, failure in
                    CompositeSyncListener(listeners, onChildStartFailure: failure)
                }),
            tailnetFactory: HydrangeaTailnetFactory(
                statusStream: { AsyncStream { _ in } },
                makeListener: { [self] _ in try await makeTailnetCandidate() },
                addresses: { [tailnetAddresses] in tailnetAddresses },
                stop: { [self] in recordTailnetStop() }),
            relayFactory: HydrangeaRelayFactory { [self] identity, baseURL, _ in
                makeRelayCandidate(identity: identity, baseURL: baseURL)
            },
            hostFactory: HydrangeaHostFactory(
                makeHost: { [self] identity, bridge, store, pushRelay, direct, membership in
                    makeHost(
                        identity: identity,
                        bridge: bridge,
                        store: store,
                        pushRelay: pushRelay,
                        directPathEnabled: direct,
                        relayMembership: membership)
                },
                startHost: { [self] host, listener in
                    try await startHost(host, listener: listener)
                },
                stopHost: { [self] host in recordHostStop(host) }),
            clock: HydrangeaNodeClock(
                now: now,
                sleep: { [timeoutClock, probedSleepDurations] duration in
                    if let timeoutClock, probedSleepDurations?.contains(duration) ?? true {
                        try await timeoutClock.sleep(duration)
                    } else {
                        try await Task.sleep(for: duration)
                    }
                }),
            persistenceRuntime: persistenceRuntime,
            hostBridge: hostBridge
                ?? HydrangeaHostDelegateBridge(delegate: delegate),
            migrationHook: self,
            supplementalListeners: [],
            clientDependencies: HydrangeaNodeClientDependencies(
                peerRuntimeFactory: HydrangeaPeerRuntimeFactory { [self] generationID, _, store, _, config in
                    recordPeerClientConfig(config)
                    return try await makePeerRuntime(generationID: generationID, store: store)
                },
                discoveryFactory: HydrangeaLANDiscoveryFactory { [self] generationID in
                    makeDiscovery(generationID: generationID)
                },
                pathMonitorFactory: HydrangeaPathMonitorFactory { [self] generationID, onChange in
                    makePathMonitor(generationID: generationID, onChange: onChange)
                },
                castMigrationPort: castMigrationPort),
            durabilityRuntimeFactory: durabilityRuntimeFactory,
            durabilityEscrow: .none,
            ownerDeviceIDProvider: ownerDeviceIDProvider,
            transferPersistence: UnavailableHydrangeaTransferPersistence(),
            transferRepository: UnavailableHydrangeaTransferRepository(),
            transferMirrorSource: EmptyHydrangeaTransferMirrorSource(),
            transferClaimProjection: NoopHydrangeaTransferClaimProjection(),
            transferTransport: HydrangeaNodeTransferTransport(),
            transferStagingRoot: FileManager.default.temporaryDirectory
                .appendingPathComponent("hydrangea-node-test-transfers", isDirectory: true),
            lockEngine: lockEngine)
        dependencies.garbageCollectionMode = garbageCollectionMode
        var delegates = HydrangeaNode.Delegates(
            host: delegate,
            durability: durabilityDataSource,
            dispatch: dispatchDelegate)
        delegates.hostConditions = hostConditions
        var configuration = Self.configuration(enabled: enabled)
        configure?(&configuration)
        let node = HydrangeaNode(
            uncheckedForTesting: configuration,
            delegates: delegates,
            serverDependencies: dependencies)
        lock.nodeTestWithLock { self.node = node }
        return node
    }

    static func selection(_ enabled: Set<ListenerTransport>) -> TransportSelection {
        TransportSelection(enabled: enabled, directPathEnabled: false)
    }

    static func configuration(enabled: Set<ListenerTransport>) -> HydrangeaNode.Configuration {
        HydrangeaNode.Configuration(
            hostName: "Node Test Host",
            selfKind: .mac,
            transports: selection(enabled),
            inboundPairingPolicy: .requireApproval,
            durabilityStoreRoot: FileManager.default.temporaryDirectory
                .appendingPathComponent("hydrangea-node-tests", isDirectory: true),
            profile: .headless)
    }

    func snapshot() -> Snapshot {
        let values = lock.nodeTestWithLock {
            (
                hosts.map {
                    HostSnapshot(
                        generation: $0.generation,
                        startCalls: $0.startCalls,
                        stopCalls: $0.stopCalls)
                },
                listeners,
                committedGenerationIDs,
                committedClientGenerationIDs,
                clients,
                discoveries,
                pathMonitors,
                lifecycle,
                tailnetStopCalls,
                storeInstanceCount)
        }
        return Snapshot(
            hosts: values.0,
            listeners: values.1.map { $0.snapshot() },
            committedGenerationIDs: values.2,
            committedClientGenerationIDs: values.3,
            clients: values.4.map { $0.snapshot() },
            discoveries: values.5.map { $0.snapshot() },
            pathMonitors: values.6.map { $0.snapshot() },
            outstandingChatWaiters: 0,
            outstandingProjectWaiters: 0,
            lifecycle: values.7,
            tailnetStopCalls: values.8,
            storeInstanceCount: values.9)
    }

    func snapshotWithNodeState() async -> Snapshot {
        let counts = await correlationCounts()
        let base = snapshot()
        return Snapshot(
            hosts: base.hosts,
            listeners: base.listeners,
            committedGenerationIDs: base.committedGenerationIDs,
            committedClientGenerationIDs: base.committedClientGenerationIDs,
            clients: base.clients,
            discoveries: base.discoveries,
            pathMonitors: base.pathMonitors,
            outstandingChatWaiters: counts.0,
            outstandingProjectWaiters: counts.1,
            lifecycle: base.lifecycle,
            tailnetStopCalls: base.tailnetStopCalls,
            storeInstanceCount: base.storeInstanceCount)
    }

    func client(generation: Int) -> NodeTestPeerClientRuntime {
        lock.nodeTestWithLock { clients[generation - 1] }
    }

    func setSendSucceeds(_ value: Bool) {
        lock.nodeTestWithLock { sendSucceeds = value }
    }

    func bridge(generation: Int) -> HydrangeaServerBridgeAdapter {
        lock.nodeTestWithLock { hosts[generation - 1].bridge }
    }

    func nodeBroadcastCount(generation: Int) -> Int {
        bridge(generation: generation).recordedNodeBroadcastCount()
    }

    func store(generation: Int) -> NodeTestCountingPairedStore {
        lock.nodeTestWithLock { hosts[generation - 1].store }
    }

    func host(generation: Int) -> SyncHost {
        lock.nodeTestWithLock { hosts[generation - 1].host }
    }

    func simulatePairing(generation: Int, device: PairedDevice) async -> Bool {
        let record = lock.nodeTestWithLock { hosts[generation - 1] }
        let approved = await record.bridge.approveMacPairing(
            deviceID: device.deviceID,
            label: device.label,
            staticPublicKey: device.staticPublicKey)
        guard approved == .approved else { return false }
        await record.store.upsert(device)
        await record.host.cancelPairing()
        await record.bridge.meshPeersChanged()
        return true
    }

    func nodeServerDidCommit(_ lease: HydrangeaNodeServerLease) async {
        await serverCommitArrivals.record()
        // The stand-in for a saturated main actor: the fold parks here until released.
        if lock.nodeTestWithLock({ holdsServerCommit }) { await serverCommitGate.wait() }
        lock.nodeTestWithLock { committedGenerationIDs.append(lease.generationID) }
    }

    /// Makes every following `nodeServerDidCommit` park on `serverCommitGate`.
    func holdServerCommitFold() {
        lock.nodeTestWithLock { holdsServerCommit = true }
    }

    func nodeClientDidCommit(_ lease: HydrangeaNodeClientLease) async {
        let client = lock.nodeTestWithLock { () -> NodeTestPeerClientRuntime? in
            committedClientGenerationIDs.append(lease.generationID)
            lifecycle.append("client-published:\(lease.generationID)")
            return clients.first { $0.generationID == lease.generationID }
        }
        client?.markPublished()
        await clientCommitSignal.record()
    }

    func nodePairedDevicesChanged(_ devices: [HydrangeaPairedDevice]) async {
        lock.nodeTestWithLock { pairedDevicePublications.append(devices) }
    }

    private func makeStore(url: URL?) -> any PairedDeviceStore {
        let base: any PairedDeviceStore = url.map { FilePairedDeviceStore(url: $0) }
            ?? InMemoryPairedDeviceStore()
        let store = NodeTestCountingPairedStore(
            base: base,
            tombstoneGate: suspension == .leaveMeshTombstone ? gate : nil)
        lock.nodeTestWithLock {
            storeInstanceCount += 1
            lifecycle.append("store-constructed:\(storeInstanceCount)")
        }
        return store
    }

    private func makeHost(
        identity: DeviceIdentity,
        bridge: any SyncHostBridge,
        store: any PairedDeviceStore,
        pushRelay: PushRelayClient?,
        directPathEnabled: Bool,
        relayMembership: @escaping @Sendable (String) async -> WireRelayMembership?
    ) -> SyncHost {
        let adapter = bridge as! HydrangeaServerBridgeAdapter
        let countingStore = store as! NodeTestCountingPairedStore
        let host = SyncHost(
            identity: identity,
            bridge: bridge,
            store: store,
            pushRelay: pushRelay,
            relayMembership: relayMembership,
            directPathEnabled: directPathEnabled)
        lock.nodeTestWithLock {
            hosts.append(HostRecord(
                generation: hosts.count + 1,
                host: host,
                bridge: adapter,
                store: countingStore,
                listener: nil))
        }
        return host
    }

    private func startHost(_ host: SyncHost, listener: any SyncListener) async throws {
        let connections = try listener.start()
        let generation = lock.nodeTestWithLock { () -> Int in
            let index = hosts.firstIndex { $0.host === host }!
            hosts[index].startCalls += 1
            hosts[index].connections = connections
            hosts[index].listener = listener
            return hosts[index].generation
        }
        if suspension == .hostStart, generation == 1 { await gate.wait() }
    }

    private func recordHostStop(_ host: SyncHost) {
        let listener = lock.nodeTestWithLock { () -> (any SyncListener)? in
            let index = hosts.firstIndex { $0.host === host }!
            hosts[index].stopCalls += 1
            lifecycle.append("host-stop:\(hosts[index].generation)")
            hosts[index].connections = nil
            defer { hosts[index].listener = nil }
            return hosts[index].listener
        }
        listener?.stop()
    }

    private func makeLANCandidate() -> HydrangeaLANListenerCandidate {
        let listener = makeListener(.lan)
        return HydrangeaLANListenerCandidate(
            listener: listener,
            assignedPort: { [lanCandidatePort] in lanCandidatePort },
            localHost: { [lanCandidateHost] in lanCandidateHost },
            injectedCandidates: { [lanCandidateHost] port in
                lanCandidateHost.map { [WireLANEndpoint(host: $0, port: port)] } ?? []
            })
    }

    private func makeTailnetCandidate() async throws -> HydrangeaTailnetListenerCandidate {
        let listener = makeListener(.tailnet)
        if suspension == .tailnetLogin, listener.generation == 1 { await gate.wait() }
        return HydrangeaTailnetListenerCandidate(listener: listener, port: 41_241)
    }

    private func makeListener(_ transport: ListenerTransport) -> NodeTestListener {
        let listener = lock.nodeTestWithLock { () -> NodeTestListener in
            let generation = hosts.last!.generation
            let listener = NodeTestListener(
                generation: generation,
                transport: transport,
                mode: listenerModes[transport] ?? .succeeds)
            listeners.append(listener)
            return listener
        }
        return listener
    }

    private func makeRelayCandidate(
        identity: DeviceIdentity,
        baseURL: URL?
    ) -> HydrangeaRelayCandidate {
        let listener = RelayListener(
            dial: { throw NodeTestFailure(message: "relay dial failed") },
            retryDelay: { _ in .seconds(3_600) },
            watchdogInterval: .seconds(3_600))
        return HydrangeaRelayCandidate(
            access: RelayAccess(
                identity: identity, baseURL: baseURL, secretStore: secretStore),
            listener: listener,
            initialFailure: relayInitialFailure,
            mintMembership: relayMembershipMinter)
    }

    private func recordTailnetStop() {
        lock.nodeTestWithLock { tailnetStopCalls += 1 }
    }

    private func makePeerRuntime(
        generationID: UInt64,
        store: any PairedDeviceStore
    ) async throws -> any HydrangeaPeerClientRuntime {
        let loadedDevices = await store.all()
        let runtime = NodeTestPeerClientRuntime(
            generationID: generationID,
            store: store,
            loadedDevices: loadedDevices,
            suspension: suspension,
            gate: gate,
            pairingRace: pairingRace,
            pairingDevice: pairingDevice,
            waiterCounts: { [weak self] in await self?.correlationCounts() ?? (0, 0) },
            sendShouldSucceed: { [weak self] in
                self?.lock.nodeTestWithLock { self?.sendSucceeds ?? false } ?? false
            },
            recordLifecycle: { [weak self] value in
                self?.lock.nodeTestWithLock { self?.lifecycle.append(value) }
            },
            sendSignal: sendSignal)
        lock.nodeTestWithLock { clients.append(runtime) }
        return runtime
    }

    private func makeDiscovery(generationID: UInt64) -> any HydrangeaLANDiscoveryRuntime {
        let discovery = NodeTestLANDiscoveryRuntime(
            generationID: generationID,
            recordLifecycle: { [weak self] value in
                self?.lock.nodeTestWithLock { self?.lifecycle.append(value) }
            })
        lock.nodeTestWithLock { discoveries.append(discovery) }
        return discovery
    }

    private func makePathMonitor(
        generationID: UInt64,
        onChange: @escaping @Sendable () -> Void
    ) -> any HydrangeaPathMonitorRuntime {
        let monitor = NodeTestPathMonitorRuntime(
            generationID: generationID,
            onChange: onChange,
            recordLifecycle: { [weak self] value in
                self?.lock.nodeTestWithLock { self?.lifecycle.append(value) }
            })
        lock.nodeTestWithLock { pathMonitors.append(monitor) }
        return monitor
    }

    private func correlationCounts() async -> (Int, Int) {
        guard let node = lock.nodeTestWithLock({ node }) else { return (0, 0) }
        return await (node.chatStartedWaiters.count, node.projectCreatedWaiters.count)
    }
}

final class NodeTestRealSyncHostRuntime: HydrangeaNodeMigrationHook, @unchecked Sendable {
    struct Snapshot: Sendable, Equatable {
        let commitCalls: Int
        let lanStartCalls: Int
        let lanStopCalls: Int
        let relayStartCalls: Int
        let relayStopCalls: Int
        let supplementalStartCalls: Int
        let supplementalStopCalls: Int
        let relaySocketCloseCalls: Int
    }

    private let identity = DeviceIdentity()
    private let secretStore = NodeTestVerifiedSecretStore()
    private let delegate = NodeTestHostDelegate()
    private let lock = NSLock()
    private let relaySocket = NodeTestRelayRoomSocket()
    private let lanListener = NodeTestListener(
        generation: 1, transport: .lan, mode: .succeeds)
    private let supplementalListener = NodeTestListener(
        generation: 1, transport: .tailnet, mode: .succeeds)
    private var relayListener: RelayListener?
    private var relayProbe: NodeTestListenerProbe?
    private var commitCalls = 0

    func makeNode() -> HydrangeaNode {
        let dependencies = HydrangeaNodeServerDependencies(
            identityLoader: HydrangeaNodeIdentityLoader(
                load: { [identity] in identity }),
            pairedStoreFactory: HydrangeaPairedStoreFactory(
                makeStore: { _ in InMemoryPairedDeviceStore() },
                resetStore: { _, _ in }),
            pairedStoreURL: nil,
            listenerFactory: HydrangeaListenerFactory(
                makeLANListener: { [lanListener] _ in
                    HydrangeaLANListenerCandidate(
                        listener: lanListener,
                        assignedPort: { 9_443 },
                        localHost: { "127.0.0.1" })
                },
                makeComposite: { [self] listeners, failure in
                    let relayListener = lock.nodeTestWithLock { self.relayListener }
                    let probed: [any SyncListener] = listeners.map { listener in
                        let probe = NodeTestListenerProbe(listener)
                        if let relayListener,
                           (listener as AnyObject) === relayListener {
                            lock.nodeTestWithLock { relayProbe = probe }
                        }
                        return probe
                    }
                    return CompositeSyncListener(
                        probed, onChildStartFailure: failure)
                }),
            tailnetFactory: HydrangeaTailnetFactory(
                statusStream: { AsyncStream { _ in } },
                makeListener: { _ in
                    throw NodeTestFailure(message: "tailnet should not be constructed")
                },
                addresses: { nil },
                stop: {}),
            relayFactory: HydrangeaRelayFactory { [self] identity, baseURL, _ in
                let listener = RelayListener(dial: { [relaySocket] in relaySocket })
                try! await listener.connect()
                lock.nodeTestWithLock { relayListener = listener }
                return HydrangeaRelayCandidate(
                    access: RelayAccess(
                        identity: identity, baseURL: baseURL, secretStore: secretStore),
                    listener: listener,
                    initialFailure: nil)
            },
            hostFactory: .live,
            clock: HydrangeaNodeClock(
                now: { Date(timeIntervalSince1970: 1_704_164_645) },
                sleep: { duration in try await Task.sleep(for: duration) }),
            persistenceRuntime: .live,
            hostBridge: HydrangeaHostDelegateBridge(delegate: delegate),
            migrationHook: self,
            supplementalListeners: [supplementalListener],
            durabilityRuntimeFactory: .live,
            durabilityEscrow: .none,
            ownerDeviceIDProvider: HydrangeaOwnerDeviceIDProvider(),
            transferPersistence: UnavailableHydrangeaTransferPersistence(),
            transferRepository: UnavailableHydrangeaTransferRepository(),
            transferMirrorSource: EmptyHydrangeaTransferMirrorSource(),
            transferClaimProjection: NoopHydrangeaTransferClaimProjection(),
            transferTransport: HydrangeaNodeTransferTransport(),
            transferStagingRoot: FileManager.default.temporaryDirectory
                .appendingPathComponent("hydrangea-node-real-host-transfers", isDirectory: true),
            lockEngine: HydrangeaLockManager())
        return HydrangeaNode(
            uncheckedForTesting: NodeTestRuntime.configuration(enabled: [.lan, .relay]),
            delegates: HydrangeaNode.Delegates(
                host: delegate,
                durability: NodeTestEmptyDurabilityDataSource(),
                dispatch: nil),
            serverDependencies: dependencies)
    }

    func snapshot() -> Snapshot {
        let relay = lock.nodeTestWithLock { (commitCalls, relayProbe) }
        let lan = lanListener.snapshot()
        let supplemental = supplementalListener.snapshot()
        let relayListener = relay.1?.snapshot() ?? .init(startCalls: 0, stopCalls: 0)
        return Snapshot(
            commitCalls: relay.0,
            lanStartCalls: lan.startCalls,
            lanStopCalls: lan.stopCalls,
            relayStartCalls: relayListener.startCalls,
            relayStopCalls: relayListener.stopCalls,
            supplementalStartCalls: supplemental.startCalls,
            supplementalStopCalls: supplemental.stopCalls,
            relaySocketCloseCalls: relaySocket.recordedCloseCalls())
    }

    func nodeServerDidCommit(_ lease: HydrangeaNodeServerLease) async {
        lock.nodeTestWithLock { commitCalls += 1 }
    }

    func nodePairedDevicesChanged(_ devices: [HydrangeaPairedDevice]) async {}
}

actor NodeTestDurabilityDataSource: HydrangeaDurabilityDataSource {
    struct Snapshot: Sendable, Equatable {
        let sessionCalls: Int
        let projectCalls: Int
    }

    struct LockSnapshot: Sendable, Equatable {
        let lockContextCalls: Int
        let preparedBatches: [HydrangeaLockPreparationBatch]
    }

    private var sessions: [HydrangeaService.SessionInput]
    private var projects: [HydrangeaService.ProjectInput]
    private var retentionRows: [HydrangeaRetentionProjectInventory]
    private var storageInventoryValue: HydrangeaStorageInventorySnapshot?
    private let sessionGate: NodeTestSuspensionGate?
    private let projectGate: NodeTestSuspensionGate?
    private var sessionCalls = 0
    private var projectCalls = 0
    private var contexts: [HydrangeaLockContext] = []
    private var preparationOutcomes: [String: HydrangeaLockPreparationBatchResult.Outcome] = [:]
    private var preparedBatches: [HydrangeaLockPreparationBatch] = []
    private var lockContextCalls = 0

    init(
        sessions: [HydrangeaService.SessionInput] = [],
        projects: [HydrangeaService.ProjectInput] = [],
        retentionRows: [HydrangeaRetentionProjectInventory] = [],
        storageInventory: HydrangeaStorageInventorySnapshot? = nil,
        sessionGate: NodeTestSuspensionGate? = nil,
        projectGate: NodeTestSuspensionGate? = nil
    ) {
        self.sessions = sessions
        self.projects = projects
        self.retentionRows = retentionRows
        self.storageInventoryValue = storageInventory
        self.sessionGate = sessionGate
        self.projectGate = projectGate
    }

    func capturableSessions() async -> [HydrangeaService.SessionInput] {
        sessionCalls += 1
        let captured = sessions
        if let sessionGate { await sessionGate.wait() }
        return captured
    }

    func projectInputs() async -> [HydrangeaService.ProjectInput] {
        projectCalls += 1
        let captured = projects
        if let projectGate { await projectGate.wait() }
        return captured
    }

    func retentionInventory() async -> [HydrangeaRetentionProjectInventory] {
        retentionRows
    }

    func storageInventory() async -> HydrangeaStorageInventorySnapshot? {
        storageInventoryValue
    }

    func lockContexts() async -> [HydrangeaLockContext] {
        lockContextCalls += 1
        return contexts
    }

    /// Replays whatever `stage(preparationOutcomes:)` staged, keyed by session id; an unstaged item
    /// comes back `.failed` rather than `.clean`, so a test that forgets to stage one cannot
    /// accidentally assert a granted lock.
    func prepareWorktreesForLockGrant(
        _ batch: HydrangeaLockPreparationBatch
    ) async -> HydrangeaLockPreparationBatchResult {
        preparedBatches.append(batch)
        return HydrangeaLockPreparationBatchResult(items: batch.items.map { item in
            HydrangeaLockPreparationBatchResult.Item(
                sessionID: item.sessionID,
                outcome: preparationOutcomes[item.sessionID] ?? .failed(reason: "not staged"))
        })
    }

    func stage(
        sessions: [HydrangeaService.SessionInput],
        projects: [HydrangeaService.ProjectInput]
    ) {
        self.sessions = sessions
        self.projects = projects
    }

    func stage(retentionRows: [HydrangeaRetentionProjectInventory]) {
        self.retentionRows = retentionRows
    }

    func stage(lockContexts: [HydrangeaLockContext]) {
        contexts = lockContexts
    }

    func stage(preparationOutcomes: [String: HydrangeaLockPreparationBatchResult.Outcome]) {
        self.preparationOutcomes = preparationOutcomes
    }

    func snapshot() -> Snapshot {
        Snapshot(sessionCalls: sessionCalls, projectCalls: projectCalls)
    }

    func lockSnapshot() -> LockSnapshot {
        LockSnapshot(lockContextCalls: lockContextCalls, preparedBatches: preparedBatches)
    }
}

/// Installs a durable *active* transfer writer for `sessionID`, so the claim authority refuses a
/// durability capture lease for it — the "a session move is in progress" precondition. Lives here
/// rather than in the test file so exercising it does not drag the transfer module's imports into
/// a file whose monorepo twin has them collapsed into `NucleicCore`.
func nodeTestHoldTransferWriter(
    _ authority: HydrangeaTransferClaimAuthority, sessionID: String
) async {
    let at = Date(timeIntervalSince1970: 1_800_000_000)
    _ = await authority.bootstrap(from: [
        SessionTransferLock(
            transferID: "node-test-transfer", sessionID: SessionID(rawValue: sessionID),
            direction: .outbound, peerDeviceID: "host-B", state: .streaming,
            createdAt: at, updatedAt: at)
    ])
}

@MainActor
final class NodeTestDurabilityRuntime: HydrangeaDurabilityRuntime, @unchecked Sendable {
    struct GarbageCollectionCall: Sendable, Equatable {
        let projectUUID: UUID
        let mode: HydrangeaGCMode
        let now: Date
        /// Recorded, not just accepted: "the scheduler builds a fresh policy for every pass" is
        /// only observable by comparing what arrived across calls, so the stub has to keep it.
        let fullModePolicy: HydrangeaGCFullModePolicy?
    }
    /// One `retireSession` the node facade routed through the producing gate.
    struct RetireCall: Sendable, Equatable {
        let sessionID: String
        let repoPath: String
    }

    struct Snapshot: Sendable, Equatable {
        let ticks: Int
        let tickSessions: [[HydrangeaService.SessionInput]]
        let tickProjects: [[HydrangeaService.ProjectInput]]
        let tickOwnerDeviceIDs: [String?]
        let maximumConcurrentProducingOperations: Int
        let activations: Int
        let deactivations: Int
        let maximumActiveReplicationTransports: Int
        let reconciles: [[String]]
        let observations: Int
        let headCallbacks: Int
        let lockCallbacks: Int
        let headsServed: Int
        let manifestsServed: Int
        let shardsServed: Int
        let baseProductions: Int
    }

    var onHeadAdvanced: (@MainActor (HydrangeaHead) -> Void)?
    var onLockLedgerAdvanced: (@MainActor (HydrangeaHead) -> Void)?
    var advertisementDidChange:
        (@Sendable (HydrangeaStorageAdvertisement) async -> Void)?

    let tickEntered = NodeTestCounterSignal()
    let reconcileEntered = NodeTestCounterSignal()
    let observeEntered = NodeTestCounterSignal()
    let baseProduceEntered = NodeTestCounterSignal()
    let restoreEntered = NodeTestCounterSignal()
    let garbageCollectionEntered = NodeTestCounterSignal()
    let garbageCollectionOutcomeRecorded = NodeTestCounterSignal()
    private let ownerDeviceID: HydrangeaOwnerDeviceIDProvider
    private let tickGate: NodeTestSuspensionGate?
    private let observeGate: NodeTestSuspensionGate?
    private let baseProduceGate: NodeTestSuspensionGate?
    private let restoreGate: NodeTestSuspensionGate?
    private let emittedHead: HydrangeaHead?
    private let garbageCollectionGate: NodeTestSuspensionGate?
    /// Parks `lockFenceSatisfied` / `storeSnapshot`: the two walks the 1034 start no longer waits
    /// for (`HydrangeaNodeStartPrereqLapsTests`).
    private let lockFenceGate: NodeTestSuspensionGate?
    private let storeSnapshotGate: NodeTestSuspensionGate?
    let lockFenceEntered = NodeTestCounterSignal()
    let storeSnapshotEntered = NodeTestCounterSignal()
    private var ticks = 0
    private var tickSessions: [[HydrangeaService.SessionInput]] = []
    private var tickProjects: [[HydrangeaService.ProjectInput]] = []
    private var tickOwnerDeviceIDs: [String?] = []
    private var retires: [RetireCall] = []
    private var producingOperations = 0
    private var maximumConcurrentProducingOperations = 0
    private var activations = 0
    private var deactivations = 0
    private var activeReplicationTransports = 0
    private var maximumActiveReplicationTransports = 0
    private var replicationTransport: HydrangeaSyncCoordinator.PeerTransport?
    private var reconciles: [[String]] = []
    private var observations = 0
    private var headCallbacks = 0
    private var lockCallbacks = 0
    private var headsServed = 0
    private var manifestsServed = 0
    private var shardsServed = 0
    private var baseProductions = 0
    private var garbageCollections: [GarbageCollectionCall] = []
    private var garbageCollectionReports: [HydrangeaGCProjectReport] = []
    private var garbageCollectionOutcomes: [HydrangeaGCOutcome]
    private var policyUpdates: [HydrangeaDurabilityPolicy] = []
    private var placementRosters: [HydrangeaPlacementRosterSnapshot] = []
    private var storageAdvertisement: HydrangeaStorageAdvertisement?
    private var peerConnectionUpdates: [[String: Bool]] = []
    private var storageLifecycleEvents: [String] = []
    private var evictionPassCalls: [HydrangeaStorageInventorySnapshot?] = []
    /// The peer set each pass was handed. Recorded because a destructive pass's holder
    /// confirmation is only as good as the peers it is allowed to ask, and the legacy port used
    /// to hand it an empty set.
    private var evictionPassPeers: [Set<String>] = []
    private var holdingLedgerReconciliations: [Date] = []
    private var pendingEvictionRecoveries = 0
    private var budgetReevaluations = 0
    var locallyEvictedProjectSet: Set<UUID>? = []
    /// Every project the producer asked the capture gate about, in order.
    private var captureAdmissionProbes: [UUID] = []
    /// What install-time crash recovery should report to diagnostics.
    var evictionRecoveryCountsValue: (recovered: Int, unresolved: Int) = (0, 0)
    private let testStoragePolicy = HydrangeaStoragePolicy(selfDeviceID: "node-test")

    init(
        ownerDeviceID: HydrangeaOwnerDeviceIDProvider,
        tickGate: NodeTestSuspensionGate? = nil,
        observeGate: NodeTestSuspensionGate? = nil,
        baseProduceGate: NodeTestSuspensionGate? = nil,
        restoreGate: NodeTestSuspensionGate? = nil,
        garbageCollectionGate: NodeTestSuspensionGate? = nil,
        garbageCollectionOutcomes: [HydrangeaGCOutcome] = [.reportOnly],
        storageAdvertisement: HydrangeaStorageAdvertisement? = nil,
        emittedHead: HydrangeaHead? = nil,
        lockFenceGate: NodeTestSuspensionGate? = nil,
        storeSnapshotGate: NodeTestSuspensionGate? = nil
    ) {
        self.lockFenceGate = lockFenceGate
        self.storeSnapshotGate = storeSnapshotGate
        self.ownerDeviceID = ownerDeviceID
        self.tickGate = tickGate
        self.observeGate = observeGate
        self.baseProduceGate = baseProduceGate
        self.restoreGate = restoreGate
        self.garbageCollectionGate = garbageCollectionGate
        self.garbageCollectionOutcomes = garbageCollectionOutcomes
        self.storageAdvertisement = storageAdvertisement
        self.emittedHead = emittedHead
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

    func updatePolicy(_ policy: HydrangeaDurabilityPolicy) async {
        policyUpdates.append(policy)
    }

    func replacePlacementRoster(_ roster: HydrangeaPlacementRosterSnapshot) async {
        placementRosters.append(roster)
        storageLifecycleEvents.append("roster")
    }

    func currentStorageAdvertisement() async -> HydrangeaStorageAdvertisement? {
        storageAdvertisement
    }

    func updatePeerConnections(_ connections: [String: Bool]) async {
        peerConnectionUpdates.append(connections)
        storageLifecycleEvents.append("connections")
    }

    func storagePolicy() async -> HydrangeaStoragePolicy { testStoragePolicy }

    func recordedPolicyUpdates() -> [HydrangeaDurabilityPolicy] { policyUpdates }
    func recordedPlacementRosters() -> [HydrangeaPlacementRosterSnapshot] {
        placementRosters
    }
    func recordedPeerConnectionUpdates() -> [[String: Bool]] { peerConnectionUpdates }
    func recordedStorageLifecycleEvents() -> [String] { storageLifecycleEvents }
    func hasAdvertisementChangeHook() -> Bool { advertisementDidChange != nil }
    func emitStorageAdvertisement(_ advertisement: HydrangeaStorageAdvertisement) async {
        await advertisementDidChange?(advertisement)
    }

    func recoverPendingEvictions() async -> [UUID] {
        pendingEvictionRecoveries += 1
        return []
    }

    func locallyEvictedProjects() async -> Set<UUID>? { locallyEvictedProjectSet }

    /// The §7.3.1 capture predicate, reproduced from this stub's knobs: the eviction set while it
    /// is readable, and otherwise the presence probe the service falls back to. Required by the
    /// protocol rather than defaulted, so a stub cannot silently admit an evicted project.
    func captureAdmission(projectUUID: UUID) async -> HydrangeaCaptureAdmission {
        captureAdmissionProbes.append(projectUUID)
        guard let locallyEvictedProjectSet else {
            guard storeProjects.contains(projectUUID) else { return .blockedHistoryUnreadable }
            return await headsSnapshot(projectUUID: projectUUID).isEmpty
                ? .blockedHistoryUnreadable : .admitted
        }
        return locallyEvictedProjectSet.contains(projectUUID) ? .blockedLocallyEvicted : .admitted
    }

    func recordedCaptureAdmissionProbes() -> [UUID] { captureAdmissionProbes }

    func evictionRecoveryCounts() async -> (recovered: Int, unresolved: Int) {
        evictionRecoveryCountsValue
    }

    func reconcileHoldingLedgers(now: Date) async {
        holdingLedgerReconciliations.append(now)
    }

    func reevaluateBudget() async { budgetReevaluations += 1 }

    func runStorageEvictionPass(
        inventory: HydrangeaStorageInventorySnapshot?, connectedPeers: Set<String>,
        now: Date, inspectAll: Bool
    ) async -> HydrangeaEvictionPassReport? {
        _ = now
        _ = inspectAll
        evictionPassCalls.append(inventory)
        evictionPassPeers.append(connectedPeers)
        guard let inventory, inventory.isComplete else { return HydrangeaEvictionPassReport() }
        let candidate = storeProjects.first { !inventory.openProjectUUIDs.contains($0) }
        guard let candidate else { return HydrangeaEvictionPassReport() }
        storeProjects.removeAll { $0 == candidate }
        evictedStoreProjects.append(candidate)
        return HydrangeaEvictionPassReport(
            inspected: [candidate],
            evicted: .init(projectUUID: candidate, bytesFreed: 0))
    }

    func recordedEvictionPassCount() -> Int { evictionPassCalls.count }
    func recordedEvictionPassPeers() -> [Set<String>] { evictionPassPeers }
    func recordedHoldingLedgerReconciliationCount() -> Int {
        holdingLedgerReconciliations.count
    }
    func recordedRecoveryCount() -> Int { pendingEvictionRecoveries }
    func recordedBudgetReevaluationCount() -> Int { budgetReevaluations }

    func retireSession(_ sessionID: String, repoPath: String) async {
        beginProducing()
        defer { endProducing() }
        retires.append(RetireCall(sessionID: sessionID, repoPath: repoPath))
    }

    /// Read separately from `snapshot()` so the `Snapshot` struct — and every existing
    /// assertion that builds one — stays exactly as it was.
    func retireCalls() -> [RetireCall] { retires }

    func fetchCopies(
        projectUUID: UUID, candidates: [String],
        progress: @escaping @Sendable (HydrangeaBackfillProgress) -> Void
    ) async throws -> HydrangeaFetchOutcome {
        _ = projectUUID
        _ = candidates
        progress(.discoveringHeads)
        return .current
    }

    func restoreWorktree(
        projectRepoPath: String, projectUUID: UUID, sessionID: String,
        at worktreePath: String, manifestID: String?, candidates: [String],
        progress: @escaping @Sendable (HydrangeaBackfillProgress) -> Void
    ) async throws -> HydrangeaRestoreOutcome {
        beginProducing()
        defer { endProducing() }
        _ = projectRepoPath
        _ = projectUUID
        _ = sessionID
        _ = worktreePath
        _ = manifestID
        _ = candidates
        progress(.discoveringHeads)
        await restoreEntered.record()
        if let restoreGate { await restoreGate.wait() }
        return .nothingToRestore
    }

    func activeReplicationTransport() -> HydrangeaSyncCoordinator.PeerTransport? {
        replicationTransport
    }

    func activateReplication(transport: HydrangeaSyncCoordinator.PeerTransport) {
        replicationTransport = transport
        activations += 1
        activeReplicationTransports += 1
        maximumActiveReplicationTransports = max(
            maximumActiveReplicationTransports,
            activeReplicationTransports)
    }

    func deactivateReplication() {
        replicationTransport = nil
        deactivations += 1
        activeReplicationTransports = max(0, activeReplicationTransports - 1)
    }

    func reconcile(peers: [String]) async {
        reconciles.append(peers)
        storageLifecycleEvents.append("reconcile")
        await reconcileEntered.record()
        guard let replicationTransport else { return }
        for peer in peers {
            _ = await replicationTransport.fetchHeads(peer, nil)
        }
    }

    func observePeerHead(
        _ head: HydrangeaHead, from deviceID: String, candidates: [String]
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
        return Data("node-manifest".utf8)
    }

    func shardBlob(id: String, projectUUID: UUID) async -> Data? {
        _ = id
        _ = projectUUID
        shardsServed += 1
        return Data("node-shard".utf8)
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
        if let emittedHead {
            lockCallbacks += 1
            onLockLedgerAdvanced?(emittedHead)
        }
    }

    func remoteLockAuthority(projectUUID: UUID, localDeviceID: String?) async -> String? {
        _ = projectUUID
        _ = localDeviceID
        return "remote-authority"
    }

    func lockFenceSatisfied(
        _ heads: [HydrangeaHead], projectRoots: [UUID: String]
    ) async -> Bool {
        _ = heads
        _ = projectRoots
        await lockFenceEntered.record()
        if let lockFenceGate { await lockFenceGate.wait() }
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
        _ project: HydrangeaService.ProjectInput, branch: String?
    ) async -> HydrangeaHead? {
        _ = project
        _ = branch
        beginProducing()
        defer { endProducing() }
        baseProductions += 1
        await baseProduceEntered.record()
        if let baseProduceGate { await baseProduceGate.wait() }
        if let emittedHead {
            headCallbacks += 1
            onHeadAdvanced?(emittedHead)
        }
        return emittedHead
    }

    func lockFold(projectUUID: UUID) async -> HydrangeaLockFold? {
        _ = projectUUID
        return nil
    }

    func storeSnapshot(peers: [String]) async -> HydrangeaStoreSnapshot {
        await storeSnapshotEntered.record()
        if let storeSnapshotGate { await storeSnapshotGate.wait() }
        return HydrangeaStoreSnapshot(
            projects: [],
            blocked: [],
            peers: peers.map {
                HydrangeaStoreSnapshot.PeerHoldings(
                    deviceID: $0,
                    reported: false,
                    caughtUp: 0,
                    behind: 0)
            })
    }

    func collectGarbage(
        projectUUID: UUID, mode: HydrangeaGCMode, now: Date,
        fullModePolicy: HydrangeaGCFullModePolicy?
    ) async -> HydrangeaGCProjectReport {
        beginProducing()
        defer { endProducing() }
        garbageCollections.append(.init(
            projectUUID: projectUUID, mode: mode, now: now, fullModePolicy: fullModePolicy))
        await garbageCollectionEntered.record()
        if let garbageCollectionGate { await garbageCollectionGate.wait() }
        let outcome = garbageCollectionOutcomes.isEmpty
            ? (mode == .reportOnly ? .reportOnly : .completed)
            : garbageCollectionOutcomes.removeFirst()
        let report = HydrangeaGCProjectReport(
            projectUUID: projectUUID, mode: mode, outcome: outcome,
            startedAt: now, completedAt: now)
        garbageCollectionReports.append(report)
        await garbageCollectionOutcomeRecorded.record()
        return report
    }

    /// Project directories this stub pretends the store holds. Set by a test that exercises the
    /// orphan-eviction path; empty otherwise, which makes eviction a no-op for every other test.
    var storeProjects: [UUID] = []
    /// UUIDs `evictStoreProject` was called with, in order.
    private(set) var evictedStoreProjects: [UUID] = []

    func knownStoreProjects() async -> [UUID] { storeProjects }

    func evictStoreProject(_ projectUUID: UUID) async {
        beginProducing()
        defer { endProducing() }
        storeProjects.removeAll { $0 == projectUUID }
        evictedStoreProjects.append(projectUUID)
    }

    func recordedStoreEvictions() -> [UUID] { evictedStoreProjects }

    func garbageCollectionCalls() -> [GarbageCollectionCall] { garbageCollections }
    func recordedGarbageCollectionReports() -> [HydrangeaGCProjectReport] {
        garbageCollectionReports
    }

    func snapshot() -> Snapshot {
        Snapshot(
            ticks: ticks,
            tickSessions: tickSessions,
            tickProjects: tickProjects,
            tickOwnerDeviceIDs: tickOwnerDeviceIDs,
            maximumConcurrentProducingOperations: maximumConcurrentProducingOperations,
            activations: activations,
            deactivations: deactivations,
            maximumActiveReplicationTransports: maximumActiveReplicationTransports,
            reconciles: reconciles,
            observations: observations,
            headCallbacks: headCallbacks,
            lockCallbacks: lockCallbacks,
            headsServed: headsServed,
            manifestsServed: manifestsServed,
            shardsServed: shardsServed,
            baseProductions: baseProductions)
    }

    private func beginProducing() {
        producingOperations += 1
        maximumConcurrentProducingOperations = max(
            maximumConcurrentProducingOperations,
            producingOperations)
    }

    private func endProducing() { producingOperations -= 1 }
}

final class NodeTestDurabilityFactoryProbe: @unchecked Sendable {
    private let lock = NSLock()
    private let runtime: NodeTestDurabilityRuntime
    private var makes = 0

    init(runtime: NodeTestDurabilityRuntime) { self.runtime = runtime }

    var factory: HydrangeaDurabilityRuntimeFactory {
        HydrangeaDurabilityRuntimeFactory { [self] _, _, _ in
            lock.nodeTestWithLock { makes += 1 }
            return runtime
        }
    }

    func makeCount() -> Int { lock.nodeTestWithLock { makes } }
}

final class NodeTestHostBridge: SyncHostBridge, @unchecked Sendable {
    struct Snapshot: Sendable, Equatable {
        let heads: Int
        let manifests: Int
        let shards: Int
        let lockWouldBlock: Int
        let lockAcquire: Int
        let lockRelease: Int
    }

    private let base: any SyncHostBridge
    private let lock = NSLock()
    private var heads = 0
    private var manifests = 0
    private var shards = 0
    private var lockWouldBlock = 0
    private var lockAcquire = 0
    private var lockRelease = 0

    init(base: any SyncHostBridge) { self.base = base }

    var hostInfo: HostInfo { get async { await base.hostInfo } }
    var capabilities: WireCapabilities { get async { await base.capabilities } }
    var hostKind: PeerKind { get async { await base.hostKind } }
    var modelCatalog: WireModelCatalog { get async { await base.modelCatalog } }
    var intelligenceCatalog: WireIntelligenceCatalog {
        get async { await base.intelligenceCatalog }
    }
    var releaseChannel: ReleaseChannel? { get async { await base.releaseChannel } }
    func sessionSummaries() async -> [WireSessionSummary] { await base.sessionSummaries() }
    func snapshot(_ id: SessionID, sinceSeq: UInt64?) async -> SessionSnapshot? {
        await base.snapshot(id, sinceSeq: sinceSeq)
    }
    func respondToApproval(
        _ id: ApprovalID, _ decision: Decision, by responder: String
    ) async throws { try await base.respondToApproval(id, decision, by: responder) }
    func sendInput(_ id: SessionID, _ input: AgentInput) async throws {
        try await base.sendInput(id, input)
    }
    func interrupt(_ id: SessionID, reason: String? = nil) async throws {
        try await base.interrupt(id, reason: reason)
    }
    func cancelQueuedMessage(_ id: SessionID, _ messageID: UUID) async throws {
        try await base.cancelQueuedMessage(id, messageID)
    }
    func dashboardSnapshot() async -> DashboardSnapshot { await base.dashboardSnapshot() }
    func startChat(_ request: StartChatRequest) async throws { try await base.startChat(request) }
    func captureTodo(_ request: CaptureTodoRequest) async throws {
        try await base.captureTodo(request)
    }
    func dispatchTodo(_ id: TodoID, in projectID: ProjectID) async throws {
        try await base.dispatchTodo(id, in: projectID)
    }
    func remoteSetTodoStatus(_ id: TodoID, _ status: TodoStatus) async throws {
        try await base.remoteSetTodoStatus(id, status)
    }
    func remoteDeleteTodo(_ id: TodoID) async throws { try await base.remoteDeleteTodo(id) }
    func renameSession(_ id: SessionID, to title: String) async throws {
        try await base.renameSession(id, to: title)
    }
    func setFavorite(_ id: SessionID, _ favorite: Bool) async throws {
        try await base.setFavorite(id, favorite)
    }
    func setArchived(_ id: SessionID, _ archived: Bool) async throws {
        try await base.setArchived(id, archived)
    }
    func deleteSessionRemote(_ id: SessionID) async throws {
        try await base.deleteSessionRemote(id)
    }
    func integrate(_ id: SessionID, _ mode: IntegrationMode) async throws {
        try await base.integrate(id, mode)
    }
    func discard(_ id: SessionID) async throws { try await base.discard(id) }
    func setSessionModel(_ id: SessionID, _ model: String?) async throws {
        try await base.setSessionModel(id, model)
    }
    func setSessionEffort(_ id: SessionID, _ effort: String?) async throws {
        try await base.setSessionEffort(id, effort)
    }
    func setSessionAuto(_ id: SessionID, _ auto: Bool) async throws {
        try await base.setSessionAuto(id, auto)
    }
    func setSessionAutoShip(_ id: SessionID, _ autoShip: Bool) async throws {
        try await base.setSessionAutoShip(id, autoShip)
    }
    func setSessionShipBranch(_ id: SessionID, _ branch: String?) async throws {
        try await base.setSessionShipBranch(id, branch)
    }
    func broadcasts() async -> AsyncStream<HostBroadcast> { await base.broadcasts() }

    func hydrangeaHeads(projectUUID: UUID?) async -> [HydrangeaHead] {
        _ = projectUUID
        lock.nodeTestWithLock { heads += 1 }
        return []
    }
    func hydrangeaManifestBlob(id: String, projectUUID: UUID) async -> Data? {
        _ = id
        _ = projectUUID
        lock.nodeTestWithLock { manifests += 1 }
        return Data("bridge-manifest".utf8)
    }
    func hydrangeaShardBlob(id: String, projectUUID: UUID) async -> Data? {
        _ = id
        _ = projectUUID
        lock.nodeTestWithLock { shards += 1 }
        return Data("bridge-shard".utf8)
    }
    func credentialTombstones() async -> [CredentialTombstone]? {
        await base.credentialTombstones()
    }
    func hydrangeaLockWouldBlock(
        _ request: HydrangeaLockRequest, from deviceID: String
    ) async -> Bool {
        _ = request
        _ = deviceID
        lock.nodeTestWithLock { lockWouldBlock += 1 }
        return false
    }
    func hydrangeaLockAcquire(
        _ request: HydrangeaLockRequest, from deviceID: String
    ) async -> HydrangeaLockDecisionMsg.Outcome {
        _ = request
        _ = deviceID
        lock.nodeTestWithLock { lockAcquire += 1 }
        return .cancelled
    }
    func hydrangeaLockRelease(
        _ request: HydrangeaLockRequest, from deviceID: String
    ) async -> Bool {
        _ = request
        _ = deviceID
        lock.nodeTestWithLock { lockRelease += 1 }
        return true
    }

    func snapshot() -> Snapshot {
        lock.nodeTestWithLock {
            Snapshot(
                heads: heads,
                manifests: manifests,
                shards: shards,
                lockWouldBlock: lockWouldBlock,
                lockAcquire: lockAcquire,
                lockRelease: lockRelease)
        }
    }
}

actor NodeTestEventLog {
    private var events: [HydrangeaNode.Event] = []
    private var peerSnapshotCount = 0
    private var dispatchOutcomeCount = 0
    private var durabilityHeadCount = 0
    private var peerWaiters: [(Int, CheckedContinuation<Void, Never>)] = []
    private var outcomeWaiters: [(Int, CheckedContinuation<Void, Never>)] = []
    private var durabilityHeadWaiters: [(Int, CheckedContinuation<Void, Never>)] = []
    private var deviceWaiters: [(String, CheckedContinuation<Void, Never>)] = []

    func record(_ event: HydrangeaNode.Event) {
        events.append(event)
        switch event {
        case .peersChanged:
            peerSnapshotCount += 1
            let ready = peerWaiters.filter { peerSnapshotCount >= $0.0 }
            peerWaiters.removeAll { peerSnapshotCount >= $0.0 }
            for (_, continuation) in ready { continuation.resume() }
            let devices = Set(events.compactMap { event -> HydrangeaPeerSnapshot? in
                guard case .peersChanged(let snapshot) = event else { return nil }
                return snapshot
            }.flatMap(\.peers).map(\.deviceID))
            let readyDevices = deviceWaiters.filter { devices.contains($0.0) }
            deviceWaiters.removeAll { devices.contains($0.0) }
            for (_, continuation) in readyDevices { continuation.resume() }
        case .dispatchOutcome:
            dispatchOutcomeCount += 1
            let ready = outcomeWaiters.filter { dispatchOutcomeCount >= $0.0 }
            outcomeWaiters.removeAll { dispatchOutcomeCount >= $0.0 }
            for (_, continuation) in ready { continuation.resume() }
        case .headAdvanced:
            durabilityHeadCount += 1
            let ready = durabilityHeadWaiters.filter { durabilityHeadCount >= $0.0 }
            durabilityHeadWaiters.removeAll { durabilityHeadCount >= $0.0 }
            for (_, continuation) in ready { continuation.resume() }
        default:
            break
        }
    }

    func waitForPeerSnapshots(_ count: Int) async {
        guard peerSnapshotCount < count else { return }
        await withCheckedContinuation { peerWaiters.append((count, $0)) }
    }

    func waitForDurabilityHeads(_ count: Int) async {
        guard durabilityHeadCount < count else { return }
        await withCheckedContinuation { durabilityHeadWaiters.append((count, $0)) }
    }

    func recordedDurabilityHeadCount() -> Int { durabilityHeadCount }

    func waitForDispatchOutcomes(_ count: Int) async {
        guard dispatchOutcomeCount < count else { return }
        await withCheckedContinuation { outcomeWaiters.append((count, $0)) }
    }

    func waitForPeer(deviceID: String) async {
        let exists = events.contains { event in
            guard case .peersChanged(let snapshot) = event else { return false }
            return snapshot.peers.contains { $0.deviceID == deviceID }
        }
        guard !exists else { return }
        await withCheckedContinuation { deviceWaiters.append((deviceID, $0)) }
    }

    func snapshot() -> [HydrangeaNode.Event] { events }
    func peerSnapshots() -> [HydrangeaPeerSnapshot] {
        events.compactMap {
            guard case .peersChanged(let snapshot) = $0 else { return nil }
            return snapshot
        }
    }
    func dispatchOutcomes() -> [HydrangeaDispatchOutcome] {
        events.compactMap {
            guard case .dispatchOutcome(let outcome) = $0 else { return nil }
            return outcome
        }
    }
}

actor NodeTestCompletionProbe {
    private var completions = 0
    private var waiters: [(Int, CheckedContinuation<Void, Never>)] = []

    func record() {
        completions += 1
        let ready = waiters.filter { completions >= $0.0 }
        waiters.removeAll { completions >= $0.0 }
        for (_, continuation) in ready { continuation.resume() }
    }

    func waitUntilCompleted(_ count: Int = 1) async {
        guard completions < count else { return }
        await withCheckedContinuation { waiters.append((count, $0)) }
    }

    func count() -> Int { completions }
}

func nodeTestEventually(
    timeout: Duration = .seconds(3),
    every interval: Duration = .milliseconds(5),
    _ predicate: @escaping @Sendable () async -> Bool
) async -> Bool {
    let deadline = ContinuousClock.now.advanced(by: timeout)
    while ContinuousClock.now < deadline {
        if await predicate() { return true }
        try? await Task.sleep(for: interval)
    }
    return await predicate()
}

func nodeTestDevice(
    id: String,
    label: String? = nil,
    pairedAt: Date = Date(timeIntervalSince1970: 1_704_164_645)
) -> PairedDevice {
    PairedDevice(
        deviceID: id,
        label: label ?? id,
        staticPublicKey: Data(repeating: UInt8(truncatingIfNeeded: id.utf8.count), count: 32),
        scope: .control,
        pairedAt: pairedAt,
        kind: .mac,
        capabilities: .hostAndAgents)
}

private extension NSLock {
    func nodeTestWithLock<Value>(_ body: () throws -> Value) rethrows -> Value {
        lock()
        defer { unlock() }
        return try body()
    }
}
