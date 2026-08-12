import Foundation
import HydrangeaProtocol
import HydrangeaMesh
@testable import HydrangeaNode

enum NodeTestSuspension: CaseIterable, Sendable {
    case tailnetLogin
    case hostStart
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
    private var upsertCalls = 0

    init(base: any PairedDeviceStore) { self.base = base }

    func device(_ id: String) async -> PairedDevice? { await base.device(id) }
    func all() async -> [PairedDevice] { await base.all() }
    func upsert(_ device: PairedDevice) async {
        upsertCalls += 1
        await base.upsert(device)
    }
    func remove(_ id: String) async { await base.remove(id) }
    func tombstones() async -> [MeshTombstone] { await base.tombstones() }
    func tombstone(_ tombstone: MeshTombstone) async { await base.tombstone(tombstone) }
    func removeTombstone(_ id: String) async { await base.removeTombstone(id) }
    func isTombstoned(_ id: String) async -> Bool { await base.isTombstoned(id) }
    func recordedUpserts() -> Int { upsertCalls }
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
    private let suspension: NodeTestSuspension?
    private let listenerModes: [ListenerTransport: NodeTestListener.Mode]
    private let pairedStoreURL: URL?
    private let relayInitialFailure: String?
    private let lock = NSLock()
    private let identity = DeviceIdentity()
    private var hosts: [HostRecord] = []
    private var listeners: [NodeTestListener] = []
    private var committedGenerationIDs: [UInt64] = []
    private var pairedDevicePublications: [[HydrangeaPairedDevice]] = []
    private var tailnetStopCalls = 0
    private var storeInstanceCount = 0

    init(
        suspension: NodeTestSuspension? = nil,
        listenerModes: [ListenerTransport: NodeTestListener.Mode] = [:],
        pairedStoreURL: URL? = nil,
        relayInitialFailure: String? = nil
    ) {
        self.suspension = suspension
        self.listenerModes = listenerModes
        self.pairedStoreURL = pairedStoreURL
        self.relayInitialFailure = relayInitialFailure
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
                sleep: { duration in try await Task.sleep(for: duration) }),
            compatibilityBridge: HydrangeaHostDelegateBridge(delegate: delegate),
            migrationHook: self,
            supplementalListeners: [])
        return HydrangeaNode(
            configuration: Self.configuration(enabled: enabled),
            delegates: HydrangeaNode.Delegates(host: delegate),
            serverDependencies: dependencies)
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
                tailnetStopCalls,
                storeInstanceCount)
        }
        return Snapshot(
            hosts: values.0,
            listeners: values.1.map { $0.snapshot() },
            committedGenerationIDs: values.2,
            tailnetStopCalls: values.3,
            storeInstanceCount: values.4)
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

    func nodeServerWillStop(generationID: UInt64) async {}

    func nodePairedDevicesChanged(_ devices: [HydrangeaPairedDevice]) async {
        lock.nodeTestWithLock { pairedDevicePublications.append(devices) }
    }

    private func makeStore(url: URL?) -> any PairedDeviceStore {
        let base: any PairedDeviceStore = url.map(FilePairedDeviceStore.init(url:))
            ?? InMemoryPairedDeviceStore()
        let store = NodeTestCountingPairedStore(base: base)
        lock.nodeTestWithLock { storeInstanceCount += 1 }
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
