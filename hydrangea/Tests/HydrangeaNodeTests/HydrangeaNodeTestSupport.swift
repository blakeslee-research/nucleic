import Foundation
import HydrangeaProtocol
import HydrangeaMesh
@testable import HydrangeaNode

enum NodeTestSuspension: CaseIterable, Sendable {
    case tailnetLogin
    case hostStart
    case clientHandlerInstallation
    case clientStart
    case outboundPairing
    case leaveMeshTombstone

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
    private var sleepers: [UUID: CheckedContinuation<Void, Error>] = [:]
    private var arrivalWaiters: [(Int, CheckedContinuation<Void, Never>)] = []
    private var cancellationWaiters: [(Int, CheckedContinuation<Void, Never>)] = []

    func sleep(_ duration: Duration) async throws {
        _ = duration
        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                started += 1
                sleepers[id] = continuation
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

    func waitUntilCancelled(_ count: Int = 1) async {
        guard cancelled < count else { return }
        await withCheckedContinuation { cancellationWaiters.append((count, $0)) }
    }

    func releaseOne() {
        guard let (id, continuation) = sleepers.first else { return }
        sleepers[id] = nil
        completed += 1
        continuation.resume()
    }

    func releaseAll() {
        let pending = sleepers
        sleepers.removeAll()
        completed += pending.count
        for continuation in pending.values { continuation.resume() }
    }

    func snapshot() -> Snapshot {
        Snapshot(
            started: started,
            cancelled: cancelled,
            completed: completed,
            outstanding: sleepers.count)
    }

    private func cancel(_ id: UUID) {
        guard let continuation = sleepers.removeValue(forKey: id) else { return }
        cancelled += 1
        continuation.resume(throwing: CancellationError())
        let ready = cancellationWaiters.filter { cancelled >= $0.0 }
        cancellationWaiters.removeAll { cancelled >= $0.0 }
        for (_, waiter) in ready { waiter.resume() }
    }
}

private struct NodeTestFailure: LocalizedError, Sendable {
    let message: String
    var errorDescription: String? { message }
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
        let localAddressUpdates: [PeerAddresses?]
        let pathChanges: Int
    }

    let generationID: UInt64
    let storeIdentity: ObjectIdentifier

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
    private var localAddressUpdates: [PeerAddresses?] = []
    private var pathChanges = 0
    private var meshRosterHandler: (@Sendable (MeshRosterPush, String) async -> Void)?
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
        _ = ingest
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

    func sendCommand(_ message: ClientMsg, to deviceID: String) async -> Bool {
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
        }
        await sendSignal.record()
        return sendShouldSucceed()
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
        return nil
    }
    func closeTransferChannel(to deviceID: String) async { _ = deviceID }
    func setHydrangeaHeadObserver(
        _ observer: @escaping @Sendable (HydrangeaHead, String) async -> Void
    ) async { _ = observer }
    func fetchHydrangeaHeads(
        projectUUID: UUID?,
        from deviceID: String
    ) async -> [HydrangeaHead]? {
        _ = projectUUID
        _ = deviceID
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
                localAddressUpdates: localAddressUpdates,
                pathChanges: pathChanges)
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

    func hostSnapshot() async -> HydrangeaHostSnapshot {
        HydrangeaHostSnapshot(
            hostInfo: HostInfo(hostID: "node-test-host", hostName: "Node Test Host"),
            hostKind: .mac,
            capabilities: WireCapabilities(
                canModifyToolInput: true,
                allowAlwaysScopes: []),
            modelCatalog: .empty,
            intelligenceCatalog: .empty)
    }

    func sessionSummaries() async -> [WireSessionSummary] { [] }
    func sessionSnapshot(_ id: SessionID, sinceSeq: UInt64?) async -> SessionSnapshot? { nil }
    func respondToApproval(
        _ id: ApprovalID, _ decision: Decision, by responder: String
    ) async throws {}
    func sendInput(_ id: SessionID, _ input: AgentInput) async throws {}
    func interrupt(_ id: SessionID) async throws {}
    func cancelQueuedMessage(_ id: SessionID, _ messageID: UUID) async throws {}
    func resolveProcessStall(_ id: SessionID, stallID: String, kill: Bool) async throws {}
    func dashboardSnapshot() async -> DashboardSnapshot { .empty }
    func startChat(_ request: StartChatRequest) async throws {}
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

final class NodeTestRuntime: HydrangeaNode2aMigrationHook, @unchecked Sendable {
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
    let timeoutClock: NodeTestClockProbe?
    private let suspension: NodeTestSuspension?
    private let listenerModes: [ListenerTransport: NodeTestListener.Mode]
    private let pairedStoreURL: URL?
    private let relayInitialFailure: String?
    private let clientOwnership: HydrangeaNodeClientOwnership
    private let pairingRace: NodeTestPairingRace
    private let pairingDevice: PairedDevice
    private let lock = NSLock()
    private let identity = DeviceIdentity()
    private weak var node: HydrangeaNode?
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
        clientOwnership: HydrangeaNodeClientOwnership = .compatibilityHook,
        pairingRace: NodeTestPairingRace = .cancellationWins,
        pairingDevice: PairedDevice = nodeTestDevice(id: "node-test-paired-device"),
        timeoutClock: NodeTestClockProbe? = nil
    ) {
        self.suspension = suspension
        self.listenerModes = listenerModes
        self.pairedStoreURL = pairedStoreURL
        self.relayInitialFailure = relayInitialFailure
        self.clientOwnership = clientOwnership
        self.pairingRace = pairingRace
        self.pairingDevice = pairingDevice
        self.timeoutClock = timeoutClock
    }

    func makeNode(enabled: Set<ListenerTransport>) -> HydrangeaNode {
        let dependencies = HydrangeaNodeServerDependencies(
            identityLoader: HydrangeaNodeIdentityLoader(
                load: { [identity] in identity },
                reset: {}),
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
                addresses: { (ip4: "100.64.0.10", ip6: nil) },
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
                now: { Date(timeIntervalSince1970: 1_704_164_645) },
                sleep: { [timeoutClock] duration in
                    if let timeoutClock { try await timeoutClock.sleep(duration) }
                    else { try await Task.sleep(for: duration) }
                }),
            compatibilityBridge: HydrangeaHostDelegateBridge(delegate: delegate),
            migrationHook: self,
            supplementalListeners: [],
            clientOwnership: clientOwnership,
            clientDependencies: HydrangeaNodeClientDependencies(
                peerRuntimeFactory: HydrangeaPeerRuntimeFactory { [self] generationID, _, store, _, _ in
                    try await makePeerRuntime(generationID: generationID, store: store)
                },
                discoveryFactory: HydrangeaLANDiscoveryFactory { [self] generationID in
                    makeDiscovery(generationID: generationID)
                },
                pathMonitorFactory: HydrangeaPathMonitorFactory { [self] generationID, onChange in
                    makePathMonitor(generationID: generationID, onChange: onChange)
                }))
        let node = HydrangeaNode(
            configuration: Self.configuration(enabled: enabled),
            delegates: HydrangeaNode.Delegates(host: delegate),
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
            inboundPairingPolicy: .requireApproval)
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

    func store(generation: Int) -> NodeTestCountingPairedStore {
        lock.nodeTestWithLock { hosts[generation - 1].store }
    }

    func simulatePairing(generation: Int, device: PairedDevice) async -> Bool {
        let record = lock.nodeTestWithLock { hosts[generation - 1] }
        let approved = await record.bridge.approveMacPairing(
            deviceID: device.deviceID,
            label: device.label)
        guard approved else { return false }
        await record.store.upsert(device)
        await record.host.cancelPairing()
        await record.bridge.meshPeersChanged()
        return true
    }

    func nodeServerDidCommit(_ lease: HydrangeaNodeServerLease) async {
        lock.nodeTestWithLock { committedGenerationIDs.append(lease.generationID) }
    }

    func nodeClientDidCommit(_ lease: HydrangeaNodeClientCompatibilityLease) async {
        let client = lock.nodeTestWithLock { () -> NodeTestPeerClientRuntime? in
            committedClientGenerationIDs.append(lease.generationID)
            lifecycle.append("client-published:\(lease.generationID)")
            return clients.first { $0.generationID == lease.generationID }
        }
        client?.markPublished()
        await clientCommitSignal.record()
    }

    func nodeServerWillStop(generationID: UInt64) async {}

    func nodePairedDevicesChanged(_ devices: [HydrangeaPairedDevice]) async {
        lock.nodeTestWithLock { pairedDevicePublications.append(devices) }
    }

    private func makeStore(url: URL?) -> any PairedDeviceStore {
        let base: any PairedDeviceStore = url.map(FilePairedDeviceStore.init(url:))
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
            assignedPort: { 9_443 },
            localHost: { "127.0.0.1" })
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
            access: RelayAccess(identity: identity, baseURL: baseURL),
            listener: listener,
            initialFailure: relayInitialFailure)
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

final class NodeTestRealSyncHostRuntime: HydrangeaNode2aMigrationHook, @unchecked Sendable {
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
                load: { [identity] in identity },
                reset: {}),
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
                    access: RelayAccess(identity: identity, baseURL: baseURL),
                    listener: listener,
                    initialFailure: nil)
            },
            hostFactory: .live,
            clock: HydrangeaNodeClock(
                now: { Date(timeIntervalSince1970: 1_704_164_645) },
                sleep: { duration in try await Task.sleep(for: duration) }),
            compatibilityBridge: HydrangeaHostDelegateBridge(delegate: delegate),
            migrationHook: self,
            supplementalListeners: [supplementalListener])
        return HydrangeaNode(
            configuration: NodeTestRuntime.configuration(enabled: [.lan, .relay]),
            delegates: HydrangeaNode.Delegates(host: delegate),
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

    func nodeServerWillStop(generationID: UInt64) async {}
    func nodePairedDevicesChanged(_ devices: [HydrangeaPairedDevice]) async {}
}

actor NodeTestEventLog {
    private var events: [HydrangeaNode.Event] = []
    private var peerSnapshotCount = 0
    private var dispatchOutcomeCount = 0
    private var peerWaiters: [(Int, CheckedContinuation<Void, Never>)] = []
    private var outcomeWaiters: [(Int, CheckedContinuation<Void, Never>)] = []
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
        default:
            break
        }
    }

    func waitForPeerSnapshots(_ count: Int) async {
        guard peerSnapshotCount < count else { return }
        await withCheckedContinuation { peerWaiters.append((count, $0)) }
    }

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
