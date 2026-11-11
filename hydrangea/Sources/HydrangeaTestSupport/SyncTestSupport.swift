import Foundation
import HydrangeaContinuity
import HydrangeaCore
import HydrangeaMesh
import HydrangeaProtocol

/// In-memory bidirectional frame pipe — a `socketpair` for `FrameChannel`. Each endpoint's
/// `send` delivers a whole frame to the peer's inbound stream (modeling post-framing
/// delivery), so the full Noise + CBOR path is exercised without real TCP.
public final class MemoryChannel: FrameChannel, @unchecked Sendable {
    public let peerDescription: String
    /// The transport this channel reports — mirrors how the real host-accepted channels self-identify
    /// (`LANChannel` → `.lan`, …). `nil` by default so existing tests exercise the "unknown transport"
    /// path; a test that drives the LAN-drop reconnect nudge pairs with `.lan`.
    public let transport: SyncTransportHint?
    private let stream: AsyncStream<Data>
    private let continuation: AsyncStream<Data>.Continuation
    private var peer: MemoryChannel?

    private init(name: String, transport: SyncTransportHint?) {
        peerDescription = name
        self.transport = transport
        var cont: AsyncStream<Data>.Continuation!
        stream = AsyncStream(bufferingPolicy: .unbounded) { cont = $0 }
        continuation = cont
    }

    public func frames() -> AsyncStream<Data> { stream }
    public func send(_ frame: Data) { peer?.continuation.yield(frame) }
    public func close() { continuation.finish(); peer?.continuation.finish() }

    public static func pair(transport: SyncTransportHint? = nil) -> (client: MemoryChannel, server: MemoryChannel) {
        let a = MemoryChannel(name: "client", transport: transport)
        let b = MemoryChannel(name: "server", transport: transport)
        a.peer = b
        b.peer = a
        return (a, b)
    }
}

/// Yields a single, already-accepted connection (the in-memory server endpoint).
public final class OneShotListener: SyncListener, @unchecked Sendable {
    private let connection: any FrameChannel
    public init(_ connection: any FrameChannel) { self.connection = connection }

    public func start() throws -> AsyncStream<any FrameChannel> {
        let conn = connection
        return AsyncStream { continuation in
            continuation.yield(conn)
            continuation.finish()
        }
    }
    public func stop() {}
}

/// A listener the test pushes connections into on demand (for multi-connection scenarios
/// like reconnect). `start()` runs synchronously inside `SyncHost.start`, so the
/// continuation is set before any `push`.
public final class ManualListener: SyncListener, @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: AsyncStream<any FrameChannel>.Continuation?
    private var starts = 0

    public init() {}
    public var startCount: Int { lock.withLock { starts } }
    public func start() throws -> AsyncStream<any FrameChannel> {
        lock.withLock { starts += 1 }
        return AsyncStream { continuation in
            lock.withLock { self.continuation = continuation }
        }
    }
    public func push(_ connection: any FrameChannel) {
        lock.withLock { continuation }?.yield(connection)
    }
    public func stop() { lock.withLock { continuation }?.finish() }
}

/// Scriptable host authority for sync tests: fixed session list/snapshot, a broadcast
/// channel, and recorded approval/input/interrupt calls.
public actor FakeSyncBridge: SyncHostBridge {
    public nonisolated let hostInfo: HostInfo
    public nonisolated let capabilities: WireCapabilities
    public nonisolated let modelCatalog: WireModelCatalog
    public nonisolated let releaseChannel: ReleaseChannel?
    private let localAddressesValue: PeerAddresses?

    private var sessions: [WireSessionSummary]
    private var snapshots: [SessionID: SessionSnapshot]
    private var peers: [PeerSummary]
    private var broadcastContinuation: AsyncStream<HostBroadcast>.Continuation?
    private let broadcastRegistrationDelay: Duration?
    public private(set) var broadcastSubscriptionStartedCount = 0
    public private(set) var broadcastSubscriptionCount = 0

    public private(set) var respondedApprovals: [(ApprovalID, Decision, String)] = []
    public private(set) var resolvedOwnedApprovals: [(ApprovalID, Decision, String)] = []
    public private(set) var sentInputs: [(SessionID, AgentInput)] = []
    public private(set) var interrupts: [(SessionID, String?)] = []
    public private(set) var skippedToolCalls: [(SessionID, String)] = []
    public private(set) var revertedSessions: [(SessionID, UInt64)] = []
    public private(set) var stoppedBackgroundWatches: [SessionID] = []
    public private(set) var releasedLocks: [SessionID] = []
    public private(set) var appRequests: [(SyncAppMessage, SyncAppMessagePeer)] = []
    private var appEventContinuations:
        [String: AsyncStream<SyncAppMessage>.Continuation] = [:]
    public var failApprovalWith: WireError?

    // Mesh P4 remainder instrumentation.
    private var approveMacPairingResponse: MacPairingApprovalOutcome = .approved
    private var suspendNextMacPairingApproval = false
    private var pendingMacPairingApproval:
        CheckedContinuation<MacPairingApprovalOutcome, Never>?
    public private(set) var macPairingRequests:
        [(deviceID: String, label: String, staticPublicKey: Data)] = []
    public private(set) var peerSummariesCalls = 0
    public private(set) var sessionSummariesCalls = 0
    public private(set) var meshPeersChangedCount = 0

    /// When set, this bridge serves Hydrangea replication from a real `HydrangeaShardStore`
    /// (HYDRANGEA_SHARDING §8.1) — pair with a `capabilities` that advertises `canServeHydrangea`.
    private let hydrangeaStore: HydrangeaShardStore?
    /// When set, this bridge arbitrates the Hydrangea lock verbs (§17.5) as a lock authority —
    /// the same thin mapping `AppStore`'s conformance performs.
    private let lockManager: HydrangeaLockManager?

    public init(
        hostInfo: HostInfo = HostInfo(hostID: "host", hostName: "Andrew's Mac"),
        capabilities: WireCapabilities = WireCapabilities(canModifyToolInput: true, allowAlwaysScopes: [.session, .toolName]),
        modelCatalog: WireModelCatalog = .empty,
        sessions: [WireSessionSummary] = [],
        snapshots: [SessionID: SessionSnapshot] = [:],
        peers: [PeerSummary] = [],
        releaseChannel: ReleaseChannel? = nil,
        localAddresses: PeerAddresses? = nil,
        hydrangeaStore: HydrangeaShardStore? = nil,
        lockManager: HydrangeaLockManager? = nil,
        broadcastRegistrationDelay: Duration? = nil
    ) {
        self.hostInfo = hostInfo
        self.capabilities = capabilities
        self.modelCatalog = modelCatalog
        self.releaseChannel = releaseChannel
        self.localAddressesValue = localAddresses
        self.sessions = sessions
        self.snapshots = snapshots
        self.peers = peers
        self.hydrangeaStore = hydrangeaStore
        self.lockManager = lockManager
        self.broadcastRegistrationDelay = broadcastRegistrationDelay
    }

    // Hydrangea replication serving (HYDRANGEA_SHARDING §8.1) — real store when provided, else the
    // protocol defaults' empty answers.
    public func hydrangeaHeads(projectUUID: UUID?) async -> [HydrangeaHead] {
        guard let hydrangeaStore, let projectUUID else { return [] }
        return Array(await hydrangeaStore.heads(projectUUID: projectUUID).values)
    }
    public func hydrangeaManifestBlob(id: String, projectUUID: UUID) async -> Data? {
        await hydrangeaStore?.manifestBlob(id: id, projectUUID: projectUUID)
    }
    public func hydrangeaShardBlob(id: String, projectUUID: UUID) async -> Data? {
        await hydrangeaStore?.shard(id: id, projectUUID: projectUUID)
    }
    public func credentialTombstones() async -> [CredentialTombstone]? { [] }

    // Hydrangea lock arbitration (§17.5) — the AppStore-conformance mapping, against the
    // injected manager. Absent manager ⇒ the protocol defaults (never-block / cancelled).
    public func hydrangeaLockWouldBlock(_ request: HydrangeaLockRequest, from deviceID: String) async -> Bool {
        guard let lockManager else { return false }
        return await lockManager.wouldBlock(
            SessionID(rawValue: request.sessionID), domain: LockDomain(request.domainRef),
            files: request.paths ?? [])
    }

    public func hydrangeaLockAcquire(_ request: HydrangeaLockRequest, from deviceID: String) async
        -> HydrangeaLockDecisionMsg.Outcome
    {
        guard let lockManager, let paths = request.paths, !paths.isEmpty else { return .cancelled }
        switch await lockManager.acquire(
            SessionID(rawValue: request.sessionID), domain: LockDomain(request.domainRef),
            files: paths)
        {
        case .granted, .grantedNeedsReground, .updateConflict: return .granted
        case .cancelled: return .cancelled
        }
    }

    public func hydrangeaLockRelease(
        _ request: HydrangeaLockRequest, from deviceID: String
    ) async -> Bool {
        guard let lockManager else { return false }
        let sid = SessionID(rawValue: request.sessionID)
        let heads = request.requiredHeads ?? []
        if let paths = request.paths {
            await lockManager.release(sid, paths: paths, requiredHeads: heads)
        } else {
            await lockManager.releaseAll(sid, requiredHeads: heads)
        }
        await lockManager.ledgerQuiesce()
        return true
    }

    public func sessionSummaries() async -> [WireSessionSummary] {
        sessionSummariesCalls += 1
        return sessions
    }
    public func snapshot(_ id: SessionID, sinceSeq: UInt64?) async -> SessionSnapshot? { snapshots[id] }
    public func peerSummaries() async -> [PeerSummary] {
        peerSummariesCalls += 1
        return peers
    }

    public var localAddresses: PeerAddresses? { localAddressesValue }

    public func approveMacPairing(
        deviceID: String,
        label: String,
        staticPublicKey: Data
    ) async -> MacPairingApprovalOutcome {
        macPairingRequests.append((deviceID, label, staticPublicKey))
        guard pendingMacPairingApproval == nil else { return .busy }
        if suspendNextMacPairingApproval {
            suspendNextMacPairingApproval = false
            return await withCheckedContinuation { pendingMacPairingApproval = $0 }
        }
        return approveMacPairingResponse
    }
    public func setApproveMacPairing(_ approve: Bool) {
        approveMacPairingResponse = approve ? .approved : .declined
    }
    public func suspendNextMacPairingApprovalRequest() { suspendNextMacPairingApproval = true }
    public func resolvePendingMacPairingApproval(_ outcome: MacPairingApprovalOutcome) {
        let continuation = pendingMacPairingApproval
        pendingMacPairingApproval = nil
        continuation?.resume(returning: outcome)
    }

    // Guest pairing (tenancy plan §4) instrumentation. Without a decider the answer is the
    // protocol default's: `approveMacPairing` mapped to member, declined or busy.
    private var inboundPairingDecider: (@Sendable (InboundPairingAsk) -> InboundPairingDecision)?
    public private(set) var inboundPairingAsks: [InboundPairingAsk] = []
    public func setInboundPairingDecider(
        _ decider: (@Sendable (InboundPairingAsk) -> InboundPairingDecision)?
    ) {
        inboundPairingDecider = decider
    }
    public func decideInboundPairing(_ ask: InboundPairingAsk) async -> InboundPairingDecision {
        inboundPairingAsks.append(ask)
        if let inboundPairingDecider { return inboundPairingDecider(ask) }
        switch await approveMacPairing(
            deviceID: ask.deviceID, label: ask.label, staticPublicKey: ask.staticPublicKey)
        {
        case .approved: return .member
        case .declined: return .declined
        case .busy: return .busy
        }
    }

    public func meshPeersChanged() async { meshPeersChangedCount += 1 }

    // Mesh "join" roster-gossip instrumentation.
    private var rosterToServe = MeshRosterPush()
    public private(set) var receivedRosters: [(push: MeshRosterPush, from: String)] = []
    public func setRosterToServe(_ roster: MeshRosterPush) { rosterToServe = roster }
    public func meshRoster() async -> MeshRosterPush { rosterToServe }
    public func mergeMeshRoster(_ push: MeshRosterPush, from deviceID: String) async {
        receivedRosters.append((push, deviceID))
    }

    public func respondToApproval(_ id: ApprovalID, _ decision: Decision, by responder: String) async throws {
        if let failApprovalWith { throw failApprovalWith }
        respondedApprovals.append((id, decision, responder))
    }
    public func resolveOwnedApproval(
        _ id: ApprovalID, _ decision: Decision, by responder: String
    ) async throws {
        if let failApprovalWith { throw failApprovalWith }
        resolvedOwnedApprovals.append((id, decision, responder))
    }
    public func sendInput(_ id: SessionID, _ input: AgentInput) async throws { sentInputs.append((id, input)) }
    public func interrupt(_ id: SessionID, reason: String?) async throws { interrupts.append((id, reason)) }
    public func skipToolCall(_ id: SessionID, toolCallID: String) async throws {
        skippedToolCalls.append((id, toolCallID))
    }
    public func revert(_ id: SessionID, toSeq: UInt64) async throws {
        revertedSessions.append((id, toSeq))
    }
    public func stopBackgroundWatches(_ id: SessionID) async throws {
        stoppedBackgroundWatches.append(id)
    }
    public func releaseLocks(_ id: SessionID) async throws { releasedLocks.append(id) }
    public func handleAppRequest(
        _ message: SyncAppMessage, from peer: SyncAppMessagePeer
    ) async throws {
        appRequests.append((message, peer))
    }
    public nonisolated func appEvents(for peer: SyncAppMessagePeer) -> AsyncStream<SyncAppMessage> {
        AsyncStream { continuation in
            Task { await self.installAppEventContinuation(continuation, for: peer.deviceID) }
        }
    }
    private func installAppEventContinuation(
        _ continuation: AsyncStream<SyncAppMessage>.Continuation,
        for deviceID: String
    ) {
        appEventContinuations[deviceID] = continuation
    }
    public func pushAppEvent(_ message: SyncAppMessage, to deviceID: String) {
        appEventContinuations[deviceID]?.yield(message)
    }
    public func appEventSubscriberCount() -> Int { appEventContinuations.count }

    public typealias LiveViewOpener = @Sendable (
        SyncLiveViewRequest, SyncLiveViewSink
    ) async throws -> any SyncLiveViewProducer
    private var liveViewOpener: LiveViewOpener?
    public func setLiveViewOpener(_ opener: @escaping LiveViewOpener) { liveViewOpener = opener }
    public func openLiveView(
        _ request: SyncLiveViewRequest, sink: SyncLiveViewSink
    ) async throws -> any SyncLiveViewProducer {
        guard let liveViewOpener else { throw LiveViewTerminated(reason: .unsupported) }
        return try await liveViewOpener(request, sink)
    }
    public private(set) var cancelledQueued: [(SessionID, UUID)] = []
    public func cancelQueuedMessage(_ id: SessionID, _ messageID: UUID) async throws {
        cancelledQueued.append((id, messageID))
    }

    // Control-scope stubs that record calls.
    public private(set) var startedChats: [StartChatRequest] = []
    public private(set) var capturedTodos: [CaptureTodoRequest] = []
    public private(set) var dispatchedTodos: [(TodoID, ProjectID)] = []
    public private(set) var todoStatuses: [(TodoID, TodoStatus)] = []
    public private(set) var deletedTodos: [TodoID] = []
    public private(set) var renamedSessions: [(SessionID, String)] = []
    public private(set) var favorites: [(SessionID, Bool)] = []
    public private(set) var archives: [(SessionID, Bool)] = []
    public private(set) var markedDone: [SessionID] = []
    public private(set) var deletedSessions: [SessionID] = []
    public private(set) var integrations: [(SessionID, IntegrationMode)] = []
    public private(set) var discards: [SessionID] = []
    public private(set) var sessionModels: [(SessionID, String?)] = []
    public private(set) var sessionEfforts: [(SessionID, String?)] = []
    public private(set) var sessionAutos: [(SessionID, Bool)] = []
    public private(set) var sessionAutoShips: [(SessionID, Bool)] = []
    public private(set) var sessionShipBranches: [(SessionID, String?)] = []
    public var dashboard = DashboardSnapshot.empty

    public func dashboardSnapshot() async -> DashboardSnapshot { dashboard }
    /// When set, `startChat` throws it instead of recording — the remote-control failure the
    /// direct-start verb has to render (an unknown project, say).
    private var startChatError: WireError?
    public func setStartChatError(_ error: WireError?) { startChatError = error }
    public func startChat(_ request: StartChatRequest) async throws {
        if let startChatError { throw startChatError }
        startedChats.append(request)
    }
    public func captureTodo(_ request: CaptureTodoRequest) async throws { capturedTodos.append(request) }
    public func dispatchTodo(_ id: TodoID, in projectID: ProjectID) async throws { dispatchedTodos.append((id, projectID)) }
    public func remoteSetTodoStatus(_ id: TodoID, _ status: TodoStatus) async throws { todoStatuses.append((id, status)) }
    public func remoteDeleteTodo(_ id: TodoID) async throws { deletedTodos.append(id) }
    public func renameSession(_ id: SessionID, to title: String) async throws { renamedSessions.append((id, title)) }
    public func setFavorite(_ id: SessionID, _ favorite: Bool) async throws { favorites.append((id, favorite)) }
    public func setArchived(_ id: SessionID, _ archived: Bool) async throws { archives.append((id, archived)) }
    public func markSessionDoneRemote(_ id: SessionID) async throws { markedDone.append(id) }
    public func deleteSessionRemote(_ id: SessionID) async throws { deletedSessions.append(id) }
    public func integrate(_ id: SessionID, _ mode: IntegrationMode) async throws { integrations.append((id, mode)) }
    public func discard(_ id: SessionID) async throws { discards.append(id) }
    public func setSessionModel(_ id: SessionID, _ model: String?) async throws { sessionModels.append((id, model)) }
    public func setSessionEffort(_ id: SessionID, _ effort: String?) async throws { sessionEfforts.append((id, effort)) }
    public func setSessionAuto(_ id: SessionID, _ auto: Bool) async throws { sessionAutos.append((id, auto)) }
    public func setSessionAutoShip(_ id: SessionID, _ autoShip: Bool) async throws { sessionAutoShips.append((id, autoShip)) }
    public func setSessionShipBranch(_ id: SessionID, _ branch: String?) async throws { sessionShipBranches.append((id, branch)) }

    // Intelligence delegation instrumentation (HYDRANGEA_RUNNER §5, item 6).
    public private(set) var intelligenceWorkers:
        [(deviceID: String, connectionID: String, profile: IntelligenceWorkerProfile)] = []
    public private(set) var intelligenceWorkerDisconnects: [(deviceID: String, connectionID: String)] = []
    public private(set) var intelligenceResults: [(result: WireIntelligenceResult, from: String)] = []
    private var intelligenceSends: [String: @Sendable (WireIntelligenceRequest) async -> Void] = [:]

    public func intelligenceWorkerConnected(
        deviceID: String, connectionID: String, profile: IntelligenceWorkerProfile,
        send: @escaping @Sendable (WireIntelligenceRequest) async -> Void
    ) async {
        intelligenceWorkers.append((deviceID, connectionID, profile))
        intelligenceSends[deviceID] = send
    }
    public func intelligenceWorkerDisconnected(deviceID: String, connectionID: String) async {
        intelligenceWorkerDisconnects.append((deviceID, connectionID))
    }
    public func receiveIntelligenceResult(_ result: WireIntelligenceResult, from deviceID: String) async {
        intelligenceResults.append((result, deviceID))
    }
    /// Drive a registered worker's send leg the way the mesh queue would.
    public func pushIntelligenceRequest(_ request: WireIntelligenceRequest, to deviceID: String) async {
        await intelligenceSends[deviceID]?(request)
    }

    public func broadcasts() async -> AsyncStream<HostBroadcast> {
        broadcastSubscriptionStartedCount += 1
        if let broadcastRegistrationDelay {
            try? await Task.sleep(for: broadcastRegistrationDelay)
        }
        broadcastSubscriptionCount += 1
        return AsyncStream { continuation in broadcastContinuation = continuation }
    }
    public func push(_ broadcast: HostBroadcast) { broadcastContinuation?.yield(broadcast) }
    public func setFailApproval(_ error: WireError?) { failApprovalWith = error }
    public func setDashboard(_ snapshot: DashboardSnapshot) { dashboard = snapshot }
    public func setSessions(_ summaries: [WireSessionSummary]) { sessions = summaries }

    // Mesh dispatch instrumentation: idempotent per requestID, like the real bridge.
    private var dispatchSessions: [String: SessionID] = [:]
    public private(set) var acknowledgedDispatchIDs: [String] = []
    public func startChatAcknowledged(
        _ request: StartChatRequest, requestID: String
    ) async -> WireChatStarted {
        acknowledgedDispatchIDs.append(requestID)
        if let existing = dispatchSessions[requestID] {
            return WireChatStarted(requestID: requestID, sessionID: existing)
        }
        let sessionID = SessionID(rawValue: "dispatched-\(dispatchSessions.count + 1)")
        dispatchSessions[requestID] = sessionID
        startedChats.append(request)
        return WireChatStarted(requestID: requestID, sessionID: sessionID)
    }

    // Mesh casting instrumentation.
    private var castTipsToServe: [CastTip] = []
    private var castCatchUpToServe: [String: [CastCatchUp]] = [:]
    public private(set) var castCatchUpRequests: [(origin: String, channel: String, afterSeq: UInt64)] = []
    public func setCastCatchUp(tips: [CastTip], batches: [String: [CastCatchUp]]) {
        castTipsToServe = tips
        castCatchUpToServe = batches
    }
    public func castTips() async -> [CastTip] { castTipsToServe }
    public func castCatchUp(origin: String, channel: String, afterSeq: UInt64) async -> [CastCatchUp] {
        castCatchUpRequests.append((origin, channel, afterSeq))
        return castCatchUpToServe["\(origin)/\(channel)"] ?? []
    }
}

/// Routes `PeerClient` dials to in-memory hosts by hostname — the dial-side companion to
/// `ManualListener`. Every dial mints a fresh `MemoryChannel` pair, pushes the server end
/// into the routed listener, and hands the client end back. Records what was dialed and
/// keeps the client-side channels so a test can sever a live connection mid-flight.
public final class LoopbackPeerDialer: PeerDialer, @unchecked Sendable {
    private let lock = NSLock()
    private var routes: [String: ManualListener] = [:]
    private var dialedEndpoints: [PeerEndpoint] = []
    private var channels: [MemoryChannel] = []

    public init() {}

    public func route(host: String, to listener: ManualListener) {
        lock.withLock { routes[host] = listener }
    }

    public var dialed: [PeerEndpoint] {
        lock.withLock { dialedEndpoints }
    }

    public var lastChannel: MemoryChannel? {
        lock.withLock { channels.last }
    }

    public func dial(_ endpoint: PeerEndpoint) async throws -> any FrameChannel {
        let host = switch endpoint {
        case .lan(let h, _), .tailnet(let h, _): h
        case .bonjour(let name, _): name
        case .relay(_, let membershipToken): membershipToken
        }
        let listener = lock.withLock { () -> ManualListener? in
            dialedEndpoints.append(endpoint)
            return routes[host]
        }
        guard let listener else { throw PeerDialError.unreachable("no route to \(host)") }
        let (client, server) = MemoryChannel.pair()
        lock.withLock { channels.append(client) }
        listener.push(server)
        return client
    }
}

/// Wraps a dialed channel to stand in for a host that predates wire-dialect negotiation (§7.2).
///
/// Such a host compares the plaintext `HandshakePreamble`'s version against its own single
/// supported value and throws inside its *handshake* stage — before any secure session exists —
/// so its `sendIfPossible(.error(…))` has nothing to seal the rejection with and the connection
/// simply closes. Modeled exactly: an unaccepted version drops the frame and closes both ends
/// without a reply. An accepted one forwards everything, so a real `SyncHost` serves the rest.
public final class LegacyPreambleGateChannel: FrameChannel, @unchecked Sendable {
    private let inner: any FrameChannel
    private let accepts: @Sendable (Int) -> Void
    private let admitted: @Sendable (Int) -> Bool
    private let lock = NSLock()
    private var sawPreamble = false
    private var rejected = false

    public init(
        inner: any FrameChannel,
        admitted: @escaping @Sendable (Int) -> Bool,
        observe: @escaping @Sendable (Int) -> Void
    ) {
        self.inner = inner
        self.admitted = admitted
        self.accepts = observe
    }

    public var peerDescription: String { inner.peerDescription }
    public var transport: SyncTransportHint? { inner.transport }
    public func frames() -> AsyncStream<Data> { inner.frames() }
    public func close() { inner.close() }

    public func send(_ frame: Data) {
        let isPreamble = lock.withLock {
            if sawPreamble { return false }
            sawPreamble = true
            return true
        }
        if isPreamble, let preamble = try? CBORDecoder().decode(
            HandshakePreamble.self, from: frame)
        {
            accepts(preamble.protocolVersion)
            guard admitted(preamble.protocolVersion) else {
                lock.withLock { rejected = true }
                inner.close()
                return
            }
        }
        guard !lock.withLock({ rejected }) else { return }
        inner.send(frame)
    }
}

/// A `LoopbackPeerDialer` whose channels only admit the wire dialects `admits` names, recording
/// every version offered so a test can assert the dial sequence (`SyncProtocol` values).
public final class LegacyOnlyPeerDialer: PeerDialer, @unchecked Sendable {
    public let inner = LoopbackPeerDialer()
    private let admits: Set<Int>
    private let lock = NSLock()
    private var versions: [Int] = []

    public init(admits: Set<Int> = [SyncProtocol.legacyVersion]) { self.admits = admits }

    public func route(host: String, to listener: ManualListener) { inner.route(host: host, to: listener) }

    /// The `HandshakePreamble.protocolVersion` of every dial, in order.
    public var offeredVersions: [Int] { lock.withLock { versions } }

    public func dial(_ endpoint: PeerEndpoint) async throws -> any FrameChannel {
        let channel = try await inner.dial(endpoint)
        let admits = self.admits
        let lock = self.lock
        return LegacyPreambleGateChannel(
            inner: channel,
            admitted: { admits.contains($0) },
            observe: { [weak self] version in
                lock.withLock { self?.versions.append(version) }
            })
    }
}

/// A canned `PeerLANBrowsing` for mesh Bonjour-rediscovery tests: returns the endpoint mapped to a
/// peer's static-key fingerprint, or nil when it isn't "on the LAN".
public struct StubLANBrowser: PeerLANBrowsing {
    public let byFingerprint: [String: PeerEndpoint]

    public init(byFingerprint: [String: PeerEndpoint]) {
        self.byFingerprint = byFingerprint
    }
    public func endpoint(forFingerprint fingerprint: String) async -> PeerEndpoint? {
        byFingerprint[fingerprint]
    }
}

/// Plural discovery fixture. Values retain caller order so tests can distinguish source ordering
/// from the candidate planner's transport ordering.
public struct StubPeerDiscovery: PeerDiscovery {
    public let byFingerprint: [String: [PeerEndpoint]]

    public init(byFingerprint: [String: [PeerEndpoint]]) {
        self.byFingerprint = byFingerprint
    }

    public init(endpoints: [PeerEndpoint]) {
        self.byFingerprint = ["*": endpoints]
    }

    public func endpoints(forFingerprint fingerprint: String) async -> [PeerEndpoint] {
        byFingerprint[fingerprint] ?? byFingerprint["*"] ?? []
    }
}

/// Buffers a `SyncClient` event stream (single-iterator) so a test can await successive
/// matches without re-iterating. `waitFor` resolves from the buffer or suspends until a
/// matching event arrives.
public actor EventRecorder {
    private var buffer: [SyncClient.Event] = []
    private var pendingPredicate: (@Sendable (SyncClient.Event) -> Bool)?
    private var continuation: CheckedContinuation<SyncClient.Event, Never>?

    public init() {}

    public func consume(_ stream: AsyncStream<SyncClient.Event>) {
        Task { [weak self] in
            for await event in stream { await self?.record(event) }
        }
    }

    private func record(_ event: SyncClient.Event) {
        if let predicate = pendingPredicate, predicate(event), let cont = continuation {
            pendingPredicate = nil; continuation = nil
            cont.resume(returning: event)
        } else {
            buffer.append(event)
        }
    }

    public func waitFor(_ predicate: @escaping @Sendable (SyncClient.Event) -> Bool) async -> SyncClient.Event {
        if let index = buffer.firstIndex(where: predicate) {
            return buffer.remove(at: index)
        }
        return await withCheckedContinuation { cont in
            pendingPredicate = predicate
            continuation = cont
        }
    }

    /// Whether any already-buffered event matches — a non-blocking probe for "this event must
    /// NOT have arrived" assertions (drive a ping/pong round-trip first to flush the pipe).
    public func hasBuffered(_ predicate: @escaping @Sendable (SyncClient.Event) -> Bool) -> Bool {
        buffer.contains(where: predicate)
    }
}

/// Poll an async accessor until it returns a non-empty collection, or the timeout elapses.
/// Robust to scheduler load (the full parallel suite) where bare `Task.yield()` spins aren't
/// enough time for a client→host round-trip to settle.
public func poll<C: Collection>(
    timeout: Duration = .seconds(3),
    every interval: Duration = .milliseconds(10),
    _ read: @Sendable () async -> C
) async -> C {
    let deadline = ContinuousClock.now.advanced(by: timeout)
    while ContinuousClock.now < deadline {
        let value = await read()
        if !value.isEmpty { return value }
        try? await Task.sleep(for: interval)
    }
    return await read()
}
