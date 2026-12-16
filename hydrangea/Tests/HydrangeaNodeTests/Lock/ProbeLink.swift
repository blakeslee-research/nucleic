import Foundation
import HydrangeaConvergence
import HydrangeaCore
import HydrangeaMesh
import HydrangeaProtocol

@testable import HydrangeaNode

// OPT-1.5's test-local transport model and the world the lock tests run in. Test-local on purpose:
// `HydrangeaTestSupport` is a public product of the package, so a link model there would be a new
// public declaration.

/// A discrete-event link model for `FrameChannel` (the protocol rule: never instant delivery).
///
/// It models an in-order queue per direction, a one-way delay, a transmit rate (bytes per second: a
/// frame occupies the transmitter for `bytes / rate`, later frames queue behind it), and cuts (every
/// frame still in flight is lost and both endpoints finish, as a dropped TCP or relay connection
/// does; a Noise-sealed stream cannot lose a frame in the middle and live on). The dialer can
/// refuse. Time is virtual: it moves only when the driver steps, so a result is a function of the
/// causal chain of sends and not of how loaded the machine is.
final class LockLink: @unchecked Sendable {
    private struct Event {
        let at: Double
        let seq: Int
        let run: @Sendable () -> Void
    }

    private let lock = NSLock()
    private var events: [Event] = []
    private var seq = 0
    private var clock = 0.0
    private var txFree: [Int: Double] = [:]
    private var activityValue = 0
    private var oneWayValue = 0.0
    private var rateValue = Double.infinity
    private var framesTo: [Int: Int] = [0: 0, 1: 0]
    private var bytesTo: [Int: Int] = [0: 0, 1: 0]

    /// Direction 0: client to host. Direction 1: host to client.
    static let toHost = 0
    static let toClient = 1

    var now: Double { lock.withLock { clock } }
    var activity: Int { lock.withLock { activityValue } }
    var pendingEvents: Int { lock.withLock { events.count } }

    func configure(oneWay: Double, bytesPerSecond: Double = .infinity) {
        lock.withLock {
            oneWayValue = oneWay
            rateValue = bytesPerSecond
        }
    }

    func frames(_ direction: Int) -> Int { lock.withLock { framesTo[direction] ?? 0 } }
    func bytes(_ direction: Int) -> Int { lock.withLock { bytesTo[direction] ?? 0 } }

    func schedule(after delay: Double, _ run: @escaping @Sendable () -> Void) {
        lock.withLock {
            seq += 1
            activityValue += 1
            events.append(Event(at: clock + max(0, delay), seq: seq, run: run))
        }
    }

    /// Virtual sleep: resumes when the driver has advanced the clock by `seconds`.
    func sleep(_ seconds: Double) async {
        await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
            schedule(after: seconds) { c.resume() }
        }
    }

    /// One frame handed to the link in `direction`: it waits for the transmitter, takes
    /// `bytes / rate`, then travels `oneWay`. Arrival order equals send order by construction.
    func transmit(direction: Int, bytes: Int, deliver: @escaping @Sendable () -> Void) {
        lock.withLock {
            let start = max(clock, txFree[direction] ?? 0)
            let tx = rateValue.isInfinite ? 0 : Double(bytes) / rateValue
            txFree[direction] = start + tx
            let arrive = start + tx + oneWayValue
            seq += 1
            activityValue += 1
            framesTo[direction, default: 0] += 1
            bytesTo[direction, default: 0] += bytes
            events.append(Event(at: arrive, seq: seq, run: deliver))
        }
    }

    /// Runs the earliest pending event and moves the clock to its time. False when none is pending.
    func step() -> Bool {
        let next: Event? = lock.withLock {
            guard let index = events.indices.min(by: {
                (events[$0].at, events[$0].seq) < (events[$1].at, events[$1].seq)
            }) else { return nil }
            let event = events.remove(at: index)
            clock = max(clock, event.at)
            activityValue += 1
            return event
        }
        guard let next else { return false }
        next.run()
        return true
    }

    /// Lets every task the last event woke run until it blocks again: the link's activity counter
    /// stays unchanged for `quiet` consecutive 1 ms real-time polls. (Under heavy load a late send
    /// would be stamped later on the virtual clock: elapsed time overstated, counts unaffected.)
    func settle(quiet: Int = 6) async {
        var stable = 0
        var last = activity
        while stable < quiet {
            try? await Task.sleep(for: .milliseconds(1))
            let current = activity
            if current == last { stable += 1 } else { stable = 0 }
            last = current
        }
    }

    /// Drives the model until `done` holds (checked only at quiet points). When nothing is pending
    /// it waits in REAL time for `patience` seconds (a client that reconnects after a cut redials on
    /// a real timer) before giving up. False when `done` never held, or the virtual `limit` passed.
    @discardableResult
    func run(
        limit: Double = 36_000, patience: Double = 0, until done: @Sendable () async -> Bool
    ) async -> Bool {
        var idleSince: Date?
        while true {
            await settle()
            if await done() { return true }
            if now > limit { return false }
            if step() {
                idleSince = nil
                continue
            }
            let started = idleSince ?? Date()
            idleSince = started
            if Date().timeIntervalSince(started) >= patience { return await done() }
            try? await Task.sleep(for: .milliseconds(20))
        }
    }
}

final class LockLinkEndpoint: FrameChannel, @unchecked Sendable {
    let peerDescription: String
    private let link: LockLink
    private let direction: Int
    private let stream: AsyncStream<Data>
    private let continuation: AsyncStream<Data>.Continuation
    private let lock = NSLock()
    private var closed = false
    fileprivate var peer: LockLinkEndpoint?

    fileprivate init(name: String, link: LockLink, direction: Int) {
        peerDescription = name
        self.link = link
        self.direction = direction
        var cont: AsyncStream<Data>.Continuation!
        stream = AsyncStream(bufferingPolicy: .unbounded) { cont = $0 }
        continuation = cont
    }

    func frames() -> AsyncStream<Data> { stream }

    func send(_ frame: Data) {
        guard !lock.withLock({ closed }) else { return }
        let target = peer
        link.transmit(direction: direction, bytes: frame.count + 4) {
            target?.continuation.yield(frame)
        }
    }

    func close() {
        let already = lock.withLock { () -> Bool in
            defer { closed = true }
            return closed
        }
        continuation.finish()
        if !already { peer?.close() }
    }

    static func pair(link: LockLink) -> (client: LockLinkEndpoint, server: LockLinkEndpoint) {
        let c = LockLinkEndpoint(name: "lock-link-client", link: link, direction: LockLink.toHost)
        let s = LockLinkEndpoint(name: "lock-link-server", link: link, direction: LockLink.toClient)
        c.peer = s
        s.peer = c
        return (c, s)
    }
}

final class LockLinkListener: SyncListener, @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: AsyncStream<any FrameChannel>.Continuation?
    func start() throws -> AsyncStream<any FrameChannel> {
        AsyncStream { continuation in lock.withLock { self.continuation = continuation } }
    }
    func push(_ connection: any FrameChannel) { lock.withLock { continuation }?.yield(connection) }
    func stop() { lock.withLock { continuation }?.finish() }
}

/// Dials the one listener through the link. `refuse` makes dials fail; `cut` closes the live
/// connection (frames in flight are lost) so the client redials.
final class LockLinkDialer: PeerDialer, @unchecked Sendable {
    let link: LockLink
    let listener: LockLinkListener
    private let lock = NSLock()
    private var refusing = false
    private var dials = 0
    private var live: LockLinkEndpoint?

    init(link: LockLink, listener: LockLinkListener) {
        self.link = link
        self.listener = listener
    }

    var dialCount: Int { lock.withLock { dials } }
    func refuse(_ value: Bool) { lock.withLock { refusing = value } }
    func cut() { lock.withLock { live }?.close() }

    func dial(_ endpoint: PeerEndpoint) async throws -> any FrameChannel {
        let refused = lock.withLock { () -> Bool in
            dials += 1
            return refusing
        }
        if refused { throw PeerDialError.unreachable("lock link: refused") }
        let (client, server) = LockLinkEndpoint.pair(link: link)
        lock.withLock { live = client }
        listener.push(server)
        return client
    }
}

/// Counts at the host: the bridge verbs it served and the ledger records its engine published.
final class LockWorldCounters: @unchecked Sendable {
    private let lock = NSLock()
    private var verbCounts: [String: Int] = [:]
    private var records: [(kind: HydrangeaLockEvent.Kind, paths: Int)] = []

    func note(verb: String) { lock.withLock { verbCounts[verb, default: 0] += 1 } }
    func note(record: HydrangeaLockLedgerRecord) {
        lock.withLock { records.append((record.kind, record.paths.count)) }
    }
    func verbs(_ verb: String) -> Int { lock.withLock { verbCounts[verb] ?? 0 } }
    var ledgerRecords: Int { lock.withLock { records.count } }
    func ledgerRecords(of kind: HydrangeaLockEvent.Kind) -> Int {
        lock.withLock { records.filter { $0.kind == kind }.count }
    }
}

/// The authority's durability data source as a counter: what the app's `lockContexts()` (a
/// main-actor snapshot of every project and session) and `prepareWorktreesForLockGrant` cost, in
/// calls. An unstaged session id comes back `.failed`, as the real preparation does for a holder
/// that is no chat.
actor LockWorldDurability: HydrangeaDurabilityDataSource {
    private(set) var lockContextCalls = 0
    private(set) var prepareCalls = 0
    /// Reads of `lockContexts()` that were held by an armed stall (see `armStall`).
    private(set) var stalledCalls = 0
    private var contexts: [HydrangeaLockContext] = []
    private var stall: LockWorldStall?
    func stage(lockContexts: [HydrangeaLockContext]) { contexts = lockContexts }
    /// The NEXT `lockContexts()` read waits for `stall` to be opened: the main-actor snapshot of
    /// every project and session is where the host's batched request spends its time before the
    /// engine turn (a busy main actor), and a release that arrives meanwhile runs first.
    func armStall(_ stall: LockWorldStall) { self.stall = stall }
    func capturableSessions() async -> [HydrangeaService.SessionInput] { [] }
    func projectInputs() async -> [HydrangeaService.ProjectInput] { [] }
    func retentionInventory() async -> [HydrangeaRetentionProjectInventory] { [] }
    func lockContexts() async -> [HydrangeaLockContext] {
        lockContextCalls += 1
        if let held = stall {
            stall = nil
            stalledCalls += 1
            await held.wait()
        }
        return contexts
    }
    func prepareWorktreesForLockGrant(
        _ batch: HydrangeaLockPreparationBatch
    ) async -> HydrangeaLockPreparationBatchResult {
        prepareCalls += 1
        return HydrangeaLockPreparationBatchResult(items: batch.items.map {
            .init(sessionID: $0.sessionID, outcome: .failed(reason: "no chat"))
        })
    }
}

/// A gate a test opens: whoever `wait`s before it is opened is parked.
actor LockWorldStall {
    private var waiters: [CheckedContinuation<Void, Never>] = []
    private var isOpen = false
    func wait() async {
        if isOpen { return }
        await withCheckedContinuation { waiters.append($0) }
    }
    func open() {
        isOpen = true
        let pending = waiters
        waiters = []
        for waiter in pending { waiter.resume() }
    }
}

/// The replicated lock fold of a DEVICE as the link model lets it lag: the authority engine's holds
/// as they were when the replica last refreshed (`interval` virtual seconds apart; 0 reads the engine
/// at the moment of the read, a fold that is never behind). `engine` is the authority's. The
/// fold of a real device is a pure function of the ledger chain it has received; this model gives it
/// the one property the tests need: it shows a grant only some time after the grant.
final class LockFoldReplica: @unchecked Sendable {
    private let lock = NSLock()
    private var published: [String: HydrangeaLockFold.Holder] = [:]
    private var running = true
    private var unreadable = false
    private let engine: HydrangeaLockManager
    private let link: LockLink
    private let interval: Double
    private let domain: LockDomain

    init(engine: HydrangeaLockManager, link: LockLink, domain: LockDomain, interval: Double) {
        self.engine = engine
        self.link = link
        self.domain = domain
        self.interval = interval
        guard interval > 0 else { return }
        Task { [weak self] in
            while let self, self.lock.withLock({ self.running }) {
                await self.refresh()
                await link.sleep(interval)
            }
        }
    }

    func stop() { lock.withLock { running = false } }
    /// A fold that cannot be read (the chain is unreadable, or no key): `read` answers nil.
    func setUnreadable(_ value: Bool) { lock.withLock { unreadable = value } }

    private func current() async -> [String: HydrangeaLockFold.Holder] {
        var out: [String: HydrangeaLockFold.Holder] = [:]
        for hold in await engine.rawState().holds where hold.domain == domain {
            out[hold.path] = HydrangeaLockFold.Holder(sessionID: hold.session.rawValue, deviceID: "device")
        }
        return out
    }

    private func refresh() async {
        let now = await current()
        lock.withLock { published = now }
    }

    func read() async -> [String: HydrangeaLockFold.Holder]? {
        if lock.withLock({ unreadable }) { return nil }
        if interval == 0 { return await current() }
        return lock.withLock { published }
    }

    /// What `HydrangeaNode+Lanes.swift` wires as `heldByMe`, over this replica.
    func heldByMe(device: String, project: UUID) -> @Sendable () async -> [String: Bool]? {
        { [self] in
            guard let held = await self.read() else { return nil }
            return HydrangeaImplicitFoldCheck.heldBy(held: held, device: device, project: project)
        }
    }
}

/// The host's bridge as the node routes it: the lock trio goes through the real node entry points
/// (`HydrangeaNode.lockWouldBlock/lockAcquire/lockRelease`: the R15 closing gate, the OPT-1.5 grant
/// gate, the real `HydrangeaLockAuthority`, the real `HydrangeaLockManager`).
actor LockWorldBridge: SyncHostBridge {
    let hostInfo = HostInfo(hostID: "lock-world-authority", hostName: "Lock World Authority")
    /// What the Welcome announces. `canTryAcquireLocks` is the host's fact: the real adapter stamps it
    /// while the node's lock authority exists; a world built as an OLDER host leaves it off.
    let capabilities: WireCapabilities
    let modelCatalog = WireModelCatalog.empty
    private let node: HydrangeaNode
    private let counters: LockWorldCounters

    init(node: HydrangeaNode, counters: LockWorldCounters, announcesTry: Bool = false) {
        self.node = node
        self.counters = counters
        var capabilities = WireCapabilities(
            canModifyToolInput: true, allowAlwaysScopes: [], canServeHydrangea: true)
        capabilities.canTryAcquireLocks = announcesTry
        self.capabilities = capabilities
    }

    func hydrangeaLockTryAcquire(
        _ request: HydrangeaLockTryRequest, from deviceID: String
    ) async -> HydrangeaLockTryDecision {
        counters.note(verb: "try")
        return await node.lockTryAcquire(request, from: deviceID)
    }

    func hydrangeaLockWouldBlock(
        _ request: HydrangeaLockRequest, from deviceID: String
    ) async -> Bool {
        counters.note(verb: "wouldBlock")
        return await node.lockWouldBlock(request, from: deviceID)
    }
    func hydrangeaLockAcquire(
        _ request: HydrangeaLockRequest, from deviceID: String
    ) async -> HydrangeaLockDecisionMsg.Outcome {
        counters.note(verb: "acquire")
        return await node.lockAcquire(request, from: deviceID)
    }
    func hydrangeaLockRelease(
        _ request: HydrangeaLockRequest, from deviceID: String
    ) async -> Bool {
        counters.note(verb: "release")
        return await node.lockRelease(request, from: deviceID)
    }

    func sessionSummaries() async -> [WireSessionSummary] { [] }
    func snapshot(_ id: SessionID, sinceSeq: UInt64?) async -> SessionSnapshot? { nil }
    func respondToApproval(_ id: ApprovalID, _ decision: Decision, by responder: String) async throws {}
    func sendInput(_ id: SessionID, _ input: AgentInput) async throws {}
    func interrupt(_ id: SessionID) async throws {}
    func cancelQueuedMessage(_ id: SessionID, _ messageID: UUID) async throws {}
    func dashboardSnapshot() async -> DashboardSnapshot { .empty }
    func startChat(_ request: StartChatRequest) async throws {}
    func captureTodo(_ request: CaptureTodoRequest) async throws {}
    func dispatchTodo(_ id: TodoID, in projectID: ProjectID) async throws {}
    func remoteSetTodoStatus(_ id: TodoID, _ status: TodoStatus) async throws {}
    func remoteDeleteTodo(_ id: TodoID) async throws {}
    func renameSession(_ id: SessionID, to title: String) async throws {}
    func setFavorite(_ id: SessionID, _ favorite: Bool) async throws {}
    func setArchived(_ id: SessionID, _ archived: Bool) async throws {}
    func deleteSessionRemote(_ id: SessionID) async throws {}
    func integrate(_ id: SessionID, _ mode: IntegrationMode) async throws {}
    func discard(_ id: SessionID) async throws {}
    func setSessionModel(_ id: SessionID, _ model: String?) async throws {}
    func setSessionEffort(_ id: SessionID, _ effort: String?) async throws {}
    func setSessionAuto(_ id: SessionID, _ auto: Bool) async throws {}
    func setSessionAutoShip(_ id: SessionID, _ autoShip: Bool) async throws {}
    func setSessionShipBranch(_ id: SessionID, _ branch: String?) async throws {}
    func hydrangeaHeads(projectUUID: UUID?) async -> [HydrangeaHead] { [] }
    func hydrangeaManifestBlob(id: String, projectUUID: UUID) async -> Data? { nil }
    func hydrangeaShardBlob(id: String, projectUUID: UUID) async -> Data? { nil }
    func credentialTombstones() async -> [CredentialTombstone]? { [] }
    func broadcasts() -> AsyncStream<HostBroadcast> { AsyncStream { _ in } }
}

final class LockWorldFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    func set() { lock.withLock { value = true } }
    var isSet: Bool { lock.withLock { value } }
}

final class LockWorldBox<T: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: T?
    func set(_ value: T) { lock.withLock { stored = value } }
    var value: T? { lock.withLock { stored } }
}

enum LockWorldError: Error { case notConnected }

/// One real client (`PeerClient`) dialing one real host (`SyncHost` over a real `HydrangeaNode`'s
/// lock entry points, `HydrangeaLockAuthority` and `HydrangeaLockManager`) through the link model.
struct LockWorld {
    let link: LockLink
    let dialer: LockLinkDialer
    let host: SyncHost
    let client: PeerClient
    let node: HydrangeaNode
    let authorityID: String
    let engine: HydrangeaLockManager
    let data: LockWorldDurability
    let counters: LockWorldCounters
    /// The device id this client authenticates with: the id the host sees as the sender of every
    /// request, and so the device an implicit holder name must carry (`user@<this>...`).
    let clientID: String
    let authorityStore: InMemoryPairedDeviceStore
    let listener: LockLinkListener
    let authorityIdentity: DeviceIdentity
    let project = UUID(uuidString: "0A0A0A0A-1234-4567-89AB-0123456789AB")!
    let domain = LockDomain("main")

    /// The per-path holder prefix of this world's client: `user@<client>:`.
    var userPrefix: String { "user@\(clientID):" }

    /// `ledgerAppendSeconds`: the service time of one ledger append on the authority, on the virtual
    /// clock (a model parameter: the appends are the engine's one serial chain).
    /// `announcesTry`: whether the host's Welcome sets `canTryAcquireLocks` (false: an older host, which
    /// would also throw on the verb). `sharing`: the link of an earlier world, so two hosts live on one
    /// virtual clock. `clientIdentity`: the identity of the client, so one device can dial two hosts.
    static func make(
        ledgerAppendSeconds: Double = 0.012, announcesTry: Bool = false, sharing: LockLink? = nil,
        clientIdentity: DeviceIdentity? = nil
    ) async throws -> LockWorld {
        let link = sharing ?? LockLink()
        let engine = HydrangeaLockManager()
        let data = LockWorldDurability()
        let counters = LockWorldCounters()

        let provider = HydrangeaOwnerDeviceIDProvider()
        provider.install("lock-world-owner")
        let delegates = HydrangeaNode.Delegates(
            host: NodeTestHostDelegate(), durability: data, dispatch: nil)
        var dependencies = HydrangeaNodeServerDependencies.live(
            hostObservation: delegates.hostObservation, hostControl: delegates.hostControl)
        dependencies.ownerDeviceIDProvider = provider
        dependencies.lockEngine = engine
        let node = HydrangeaNode(
            uncheckedForTesting: HydrangeaNode.Configuration(
                hostName: "lock-world", selfKind: .mac,
                transports: TransportSelection(enabled: [], directPathEnabled: false),
                inboundPairingPolicy: .requireApproval,
                durabilityStoreRoot: FileManager.default.temporaryDirectory
                    .appendingPathComponent("lock-world-\(UUID().uuidString)", isDirectory: true),
                profile: .headless),
            delegates: delegates, serverDependencies: dependencies)
        await node.activateLockAuthority()
        // The ledger append is where the fsyncs are: counted per record, and given a service time on
        // the virtual clock.
        await engine.setLedgerAppend { record in
            counters.note(record: record)
            if ledgerAppendSeconds > 0 { await link.sleep(ledgerAppendSeconds) }
        }

        let authorityIdentity = DeviceIdentity()
        let authorityStore = InMemoryPairedDeviceStore()
        let listener = LockLinkListener()
        let host = SyncHost(
            identity: authorityIdentity,
            bridge: LockWorldBridge(node: node, counters: counters, announcesTry: announcesTry),
            store: authorityStore, dedupGrace: .milliseconds(50))
        try await host.start(listener: listener)

        let clientIdentity = clientIdentity ?? DeviceIdentity()
        await authorityStore.upsert(PairedDevice(
            deviceID: clientIdentity.hostID, label: "Lock World Mac",
            staticPublicKey: clientIdentity.staticPublicKey,
            scope: .control, pairedAt: Date(), kind: .mac, capabilities: .hostAndAgents))
        let clientStore = InMemoryPairedDeviceStore()
        await clientStore.upsert(PairedDevice(
            deviceID: authorityIdentity.hostID, label: "Authority Mac",
            staticPublicKey: authorityIdentity.staticPublicKey,
            scope: .control, pairedAt: Date(), kind: .mac, capabilities: .hostAndAgents,
            relayMembershipToken: "authority-token"))
        let dialer = LockLinkDialer(link: link, listener: listener)
        let client = PeerClient(
            identity: clientIdentity, store: clientStore, dialer: dialer,
            config: PeerClient.Config(
                deviceID: clientIdentity.hostID, deviceLabel: "Lock World Mac",
                maxReconnectDelay: .milliseconds(50), idleRecheckDelay: .milliseconds(50),
                directEnabled: false))
        _ = await client.start()
        let world = LockWorld(
            link: link, dialer: dialer, host: host, client: client, node: node,
            authorityID: authorityIdentity.hostID, engine: engine, data: data, counters: counters,
            clientID: clientIdentity.hostID, authorityStore: authorityStore, listener: listener,
            authorityIdentity: authorityIdentity)
        let connected = await link.run {
            (await client.presences()).contains { $0.connected }
        }
        guard connected else { throw LockWorldError.notConnected }
        // The host's first pushes after the Welcome (peer and session lists) land now, not inside a
        // test's measurement.
        await link.run { link.pendingEvents == 0 }
        await world.idle(1.0)
        return world
    }

    func stop() async {
        await client.stop()
        await host.stop()
    }

    /// A second device (its own identity and `PeerClient`) dialing this world's host: the sender of
    /// its requests is that device, so its implicit holders carry its id.
    func addClient() async throws -> (client: PeerClient, id: String) {
        let identity = DeviceIdentity()
        await authorityStore.upsert(PairedDevice(
            deviceID: identity.hostID, label: "Second Mac", staticPublicKey: identity.staticPublicKey,
            scope: .control, pairedAt: Date(), kind: .mac, capabilities: .hostAndAgents))
        let store = InMemoryPairedDeviceStore()
        await store.upsert(PairedDevice(
            deviceID: authorityIdentity.hostID, label: "Authority Mac",
            staticPublicKey: authorityIdentity.staticPublicKey,
            scope: .control, pairedAt: Date(), kind: .mac, capabilities: .hostAndAgents,
            relayMembershipToken: "authority-token"))
        let second = PeerClient(
            identity: identity, store: store, dialer: LockLinkDialer(link: link, listener: listener),
            config: PeerClient.Config(
                deviceID: identity.hostID, deviceLabel: "Second Mac",
                maxReconnectDelay: .milliseconds(50), idleRecheckDelay: .milliseconds(50),
                directEnabled: false))
        _ = await second.start()
        let connected = await link.run {
            (await second.presences()).contains { $0.connected }
        }
        guard connected else { throw LockWorldError.notConnected }
        await link.run { link.pendingEvents == 0 }
        return (second, identity.hostID)
    }

    /// The real port, wired as `makeImplicitLocks` wires it (`HydrangeaNode+Lanes.swift`), for this
    /// world's authority, with the virtual clock.
    /// `knowsTheBatch`: false builds the port of a client that predates the batched request (it never
    /// asks for the capability and never sends the verb).
    /// `device`: the device the port holds as (default: this world's client, the sender the host
    /// sees); `via`: the client it speaks through (default: this world's own).
    func makePort(
        device: String? = nil, via: PeerClient? = nil, heldElsewhere: Set<String>? = nil,
        knowsTheBatch: Bool = true, engine localEngine: HydrangeaLockManager = HydrangeaLockManager()
    ) -> HydrangeaNodeImplicitLockPort {
        let client = via ?? client, project = project, domain = domain, authorityID = authorityID
        let device = device ?? clientID
        let link = link
        var port = HydrangeaNodeImplicitLockPort(
            deviceID: device, projectUUID: project, domain: domain, engine: localEngine,
            remoteAuthority: { authorityID },
            wireAcquire: { holder, path, authority, onQueued in
                await client.hydrangeaLockAcquire(
                    projectUUID: project, domainRef: domain.ref, sessionID: holder,
                    paths: [path], from: authority, onQueued: onQueued)
            },
            wireRelease: { holder, authority in
                await client.hydrangeaLockRelease(
                    projectUUID: project, domainRef: domain.ref, sessionID: holder,
                    paths: nil, requiredHeads: [], from: authority)
            })
        if knowsTheBatch {
            port.wireTry = { holder, paths, authority in
                await client.hydrangeaLockTryAcquire(
                    projectUUID: project, domainRef: domain.ref, sessionID: holder, paths: paths,
                    authorityEpoch: nil, from: authority)
            }
            port.wireCapability = { authority in await client.canTryAcquireLocks(on: authority) }
            port.wireReleasePaths = { holder, paths, authority in
                await client.hydrangeaLockRelease(
                    projectUUID: project, domainRef: domain.ref, sessionID: holder, paths: paths,
                    requiredHeads: [], from: authority)
            }
        }
        port.now = { Date(timeIntervalSince1970: 1_800_000_000 + link.now) }
        if let heldElsewhere { port.heldElsewhere = { $0.intersection(heldElsewhere) } }
        return port
    }

    func makeLocks(port: HydrangeaNodeImplicitLockPort? = nil) -> ImplicitPathLocks {
        let link = link
        return ImplicitPathLocks(
            port: port ?? makePort(),
            now: { Date(timeIntervalSince1970: 1_800_000_000 + link.now) })
    }

    struct Cost {
        var elapsed: Double
        var up: Int, down: Int
        var wouldBlock: Int, acquire: Int, release: Int
        var ledger: Int, contexts: Int, prepares: Int
        var finished: Bool
    }

    private func snapshot() async -> (
        at: Double, up: Int, down: Int, wouldBlock: Int, acquire: Int, release: Int,
        ledger: Int, contexts: Int, prepares: Int
    ) {
        (link.now, link.frames(LockLink.toHost), link.frames(LockLink.toClient),
         counters.verbs("wouldBlock"), counters.verbs("acquire"), counters.verbs("release"),
         counters.ledgerRecords, await data.lockContextCalls, await data.prepareCalls)
    }

    /// Runs `operation` to completion on the link and reports what it cost. The elapsed time is
    /// what the caller waited; the ledger appends the engine chains behind it are drained
    /// afterwards so the counts are complete.
    func measure(
        limit: Double = 36_000, patience: Double = 3,
        _ operation: @escaping @Sendable () async -> Void
    ) async -> Cost {
        let before = await snapshot()
        let done = LockWorldFlag()
        let task = Task { await operation(); done.set() }
        let finished = await link.run(limit: before.at + limit, patience: patience) { done.isSet }
        if !finished { task.cancel() }
        let after = await snapshot()
        let drained = LockWorldFlag()
        let engine = engine
        Task { await engine.ledgerQuiesce(); drained.set() }
        await link.run(limit: after.at + limit) { drained.isSet }
        let end = await snapshot()
        return Cost(
            elapsed: after.at - before.at, up: after.up - before.up, down: after.down - before.down,
            wouldBlock: after.wouldBlock - before.wouldBlock, acquire: after.acquire - before.acquire,
            release: after.release - before.release, ledger: end.ledger - before.ledger,
            contexts: end.contexts - before.contexts, prepares: end.prepares - before.prepares,
            finished: finished)
    }

    /// Advances the virtual clock by `seconds` with nothing else happening.
    func idle(_ seconds: Double) async {
        _ = await measure { await link.sleep(seconds) }
    }
}

/// Test-only reach into the authority's bookkeeping: the origin a successor recovers from the
/// replicated fold, and an ask that is in flight (the state a request is in between its origin write
/// and its engine turn, which no test can hold still on a real wire).
extension HydrangeaLockAuthority {
    func adoptOriginForTest(_ session: SessionID, device: String, project: UUID) {
        remoteLockSessions[session] = RemoteLockSession(deviceID: device, projectUUID: project)
    }

    func setAsksInFlightForTest(_ session: SessionID, _ count: Int) {
        triesInFlight[session] = count > 0 ? count : nil
    }
}
